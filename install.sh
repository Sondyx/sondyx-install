#!/usr/bin/env bash
#
# Installation de Sondyx — supervision réseau auto-hébergée.
#
#   curl -fsSLO https://get.sondyx.com/install.sh
#   sudo bash install.sh
#
# Le script est autonome : il écrit lui-même docker-compose.yml et .env, puis
# tire des images déjà construites. Aucun code source n'est téléchargé, rien
# n'est compilé sur la machine.
#
# Options
#   --local              construit depuis les sources du répertoire courant
#                        au lieu de tirer les images (développement)
#   --unattended FICHIER installe sans question, en lisant les réponses
#   --update             met à jour une installation existante
#   --help               affiche cette aide
#
set -euo pipefail

VERSION_SCRIPT="1.1"
PROJET="sondyx"
SOUS_RESEAU="172.20.0.0/16"
#: Répertoire du script, pour retrouver les sources en mode --local.
SOURCES="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REGISTRY_DEFAUT="ghcr.io/sondyx"
VERSION_DEFAUT="latest"
REPERTOIRE_DEFAUT="/opt/sondyx"
#: Compose identifie un déploiement par son NOM DE PROJET, pas par son
#: répertoire. Deux installations qui le partagent se recouvrent : la
#: seconde adopte les conteneurs de la première et les redémarre avec ses
#: propres secrets. D'où un nom réglable, et repris dans le .env pour que
#: toute commande « docker compose » lancée là vise bien ce déploiement.
PROJET_DEFAUT="sondyx"
#: Premier /16 essayé pour le réseau Docker. Il est figé une fois choisi :
#: la supervision de la machine hôte vise l'adresse de passerelle, sur
#: laquelle son agent SNMP écoute. Laissée au choix de Docker, elle change
#: dès que le réseau est recréé et les sondes visant l'hôte tombent.
SOUS_RESEAU_DEFAUT="172.20.0.0/16"
PORT_WEB_DEFAUT="80"
PORT_DB_DEFAUT="5432"
FUSEAU_DEFAUT="Europe/Paris"
RETENTION_DEFAUT="365"
ADMIN_DEFAUT="admin"

MODE_LOCAL=0
MODE_UPDATE=0
FICHIER_REPONSES=""

# --------------------------------------------------------------------------
# Affichage
# --------------------------------------------------------------------------
if [ -t 1 ]; then
    C_TITRE=$'\033[1;36m'; C_OK=$'\033[0;32m'; C_ALERTE=$'\033[0;33m'
    C_ERREUR=$'\033[0;31m'; C_FIN=$'\033[0m'
else
    C_TITRE=""; C_OK=""; C_ALERTE=""; C_ERREUR=""; C_FIN=""
fi

titre()  { printf '\n%s== %s ==%s\n' "$C_TITRE" "$1" "$C_FIN"; }
info()   { printf '   %s\n' "$1"; }
ok()     { printf '%s ✓ %s%s\n' "$C_OK" "$1" "$C_FIN"; }
alerte() { printf '%s ! %s%s\n' "$C_ALERTE" "$1" "$C_FIN"; }
echec()  { printf '%s ✗ %s%s\n' "$C_ERREUR" "$1" "$C_FIN" >&2; exit 1; }

# --------------------------------------------------------------------------
# Saisie
# --------------------------------------------------------------------------
#: Réponses préchargées en mode --unattended.
declare -A REPONSES

demander() {
    # demander <clé> <question> <défaut>
    local cle="$1" question="$2" defaut="${3:-}" saisie
    if [ -n "${REPONSES[$cle]+x}" ]; then
        printf '%s\n' "${REPONSES[$cle]}"
        return
    fi
    if [ -n "$FICHIER_REPONSES" ]; then
        printf '%s\n' "$defaut"
        return
    fi
    read -r -p "   $question [$defaut] : " saisie </dev/tty
    printf '%s\n' "${saisie:-$defaut}"
}

demander_secret() {
    local cle="$1" question="$2" saisie confirmation
    if [ -n "${REPONSES[$cle]+x}" ]; then
        printf '%s\n' "${REPONSES[$cle]}"
        return
    fi
    [ -n "$FICHIER_REPONSES" ] && echec "Réponse « $cle » absente du fichier de réponses"

    while true; do
        read -r -s -p "   $question : " saisie </dev/tty; echo >/dev/tty
        [ ${#saisie} -lt 8 ] && { echo "   Huit caractères minimum." >/dev/tty; continue; }
        read -r -s -p "   Confirmer : " confirmation </dev/tty; echo >/dev/tty
        [ "$saisie" = "$confirmation" ] && break
        echo "   Les deux saisies diffèrent." >/dev/tty
    done
    printf '%s\n' "$saisie"
}

confirmer() {
    # confirmer <clé> <question> <o|n par défaut>
    local reponse
    reponse="$(demander "$1" "$2 (o/n)" "$3")"
    [[ "$reponse" =~ ^[oOyY] ]]
}

# --------------------------------------------------------------------------
# Secrets
# --------------------------------------------------------------------------
secret_hex() { openssl rand -hex 32; }

volume_donnees_existe() {
    docker volume inspect "${PROJET}_pgdata" >/dev/null 2>&1
}

lire_secret() {
    # lire_secret <fichier .env> <clé>
    # Fichier absent : rien à lire, et surtout pas d'erreur — la fonction est
    # appelée avant qu'une installation existe.
    [ -f "$1" ] || return 0
    sed -n "s/^$2=//p" "$1" | head -1
}

reprendre_secrets_existants() {
    # Un volume de données déjà présent impose de reprendre les secrets qui
    # l'accompagnent :
    #
    # - POSTGRES_PASSWORD : PostgreSQL fixe le mot de passe à la création du
    #   répertoire de données et ignore la variable ensuite. En générer un
    #   nouveau rend la base inaccessible — l'API boucle sur « password
    #   authentication failed » et l'interface répond 502.
    # - FERNET_KEY : sans elle, tous les identifiants chiffrés en base
    #   (communautés SNMP, mots de passe WinRM et SMTP) deviennent illisibles.
    #
    # Aucun des deux n'est récupérable après coup si le fichier d'origine est
    # perdu : mieux vaut refuser d'installer que produire une base morte.
    volume_donnees_existe || return 0

    titre "Données existantes détectées"
    alerte "Le volume « ${PROJET}_pgdata » existe déjà sur cette machine."
    info "Ses données ne sont lisibles qu'avec les secrets d'origine."

    # Candidats limités aux répertoires d'installation. Le .env du dossier
    # de sources appartient à une instance de développement, pas au volume
    # qu'on cherche à rouvrir : le proposer conduit à installer avec le mot
    # de passe d'une autre base, et l'API boucle ensuite sur « password
    # authentication failed » sans que rien ne dise pourquoi.
    local defaut=""
    for candidat in "$REPERTOIRE/.env" /opt/sondyx/.env; do
        [ -f "$candidat" ] && { defaut="$candidat"; break; }
    done

    local chemin
    chemin="$(demander "env_existant" \
        "Chemin du .env de l'installation d'origine" "$defaut")"

    if [ -z "$chemin" ] || [ ! -f "$chemin" ]; then
        echec "Fichier introuvable. Retrouvez le .env d'origine, ou supprimez
   définitivement les données existantes avant de réinstaller :
     docker volume rm ${PROJET}_pgdata ${PROJET}_mibs"
    fi

    local repris=""
    for cle in POSTGRES_PASSWORD FERNET_KEY JWT_SECRET; do
        local valeur; valeur="$(lire_secret "$chemin" "$cle")"
        [ -z "$valeur" ] && echec "$cle absent de $chemin"
        case "$cle" in
            POSTGRES_PASSWORD) MDP_POSTGRES="$valeur" ;;
            FERNET_KEY)        CLE_FERNET="$valeur" ;;
            JWT_SECRET)        SECRET_JWT="$valeur" ;;
        esac
        repris="$repris $cle"
    done
    ok "Secrets repris de $chemin :$repris"
    SECRETS_REPRIS=1
}

cle_fernet() {
    # Fernet exige 32 octets encodés en base64 url-safe. openssl produit du
    # base64 standard : on convertit les deux caractères qui diffèrent.
    openssl rand 32 | base64 | tr '+/' '-_' | tr -d '\n'
}

# --------------------------------------------------------------------------
# Prérequis
# --------------------------------------------------------------------------
verifier_prerequis() {
    titre "Vérification des prérequis"

    [ "$(id -u)" -eq 0 ] || echec "Ce script doit être lancé en root (sudo bash install.sh)"

    local arch; arch="$(uname -m)"
    case "$arch" in
        x86_64|aarch64|arm64) ok "Architecture $arch" ;;
        *) echec "Architecture non supportée : $arch (x86_64 ou arm64 attendus)" ;;
    esac

    for outil in openssl curl sed awk df; do
        command -v "$outil" >/dev/null || echec "$outil est requis et absent de cette machine"
    done
    ok "Outils système présents"

    verifier_memoire
    verifier_espace_disque

    if ! command -v docker >/dev/null; then
        alerte "Docker n'est pas installé."
        if confirmer "installer_docker" "L'installer maintenant (script officiel Docker)" "o"; then
            curl -fsSL https://get.docker.com | sh || echec "Installation de Docker impossible"
        else
            echec "Docker est indispensable. Installation interrompue."
        fi
    fi
    ok "Docker $(docker --version | awk '{print $3}' | tr -d ,)"

    docker compose version >/dev/null 2>&1 \
        || echec "Le plugin « docker compose » est absent. Installez docker-compose-plugin."

    # Compose v2 au minimum : le fichier généré utilise « depends_on » avec
    # condition de bonne santé, que la v1 ignore silencieusement. L'API
    # démarrerait alors avant la base, sans message d'erreur.
    local version_compose majeur
    version_compose="$(docker compose version --short 2>/dev/null | tr -d 'v')"
    majeur="${version_compose%%.*}"
    if [ -n "$majeur" ] && [ "$majeur" -lt 2 ] 2>/dev/null; then
        echec "Docker Compose $version_compose est trop ancien ; la version 2 est requise."
    fi
    ok "Docker Compose ${version_compose:-v2}"

    docker info >/dev/null 2>&1 || echec "Le démon Docker ne répond pas. Est-il démarré ?"
}

verifier_memoire() {
    # Quatre conteneurs dont une base de données : en dessous de 2 Go, la
    # machine tiendra mais souffrira dès quelques dizaines de sondes.
    local ko
    ko="$(awk '/^MemTotal:/ {print $2}' /proc/meminfo 2>/dev/null || echo 0)"
    if [ "$ko" -gt 0 ] && [ "$ko" -lt 1900000 ]; then
        alerte "Mémoire disponible : $((ko / 1024)) Mo. 2 Go sont recommandés."
        confirmer "memoire_faible" "Continuer quand même" "o" \
            || echec "Installation interrompue."
    else
        ok "Mémoire $((ko / 1024)) Mo"
    fi
}

verifier_espace_disque() {
    # Les images pèsent environ 600 Mo, la base grandit ensuite. Manquer de
    # place en cours de route laisse une installation à moitié faite, bien
    # plus pénible qu'un refus immédiat.
    local cible="/var/lib/docker" mo
    [ -d "$cible" ] || cible="/var/lib"
    mo="$(df -Pm "$cible" 2>/dev/null | awk 'NR==2 {print $4}')"
    [ -z "$mo" ] && { alerte "Espace disque non mesurable sur $cible"; return; }

    if [ "$mo" -lt 5000 ]; then
        alerte "Espace libre sur $cible : $mo Mo. 5 Go sont recommandés."
        confirmer "disque_faible" "Continuer quand même" "n" \
            || echec "Libérez de la place et relancez."
    else
        ok "Espace disque $((mo / 1024)) Go libres"
    fi
}

sous_reseau_occupe() {
    # Vrai si un réseau Docker recouvre ce bloc, même partiellement : Docker
    # refuse « Pool overlaps with other one on this address space » dès qu'il
    # y a intersection, pas seulement à l'identique. Un 172.20.1.0/24 déjà
    # posé interdit donc tout autant 172.20.0.0/16.
    #
    # Les sous-réseaux sont rassemblés avant d'être filtrés : un filtre qui
    # sort dès la première correspondance casserait le tube en amont — et
    # sous « set -o pipefail », la fonction rendrait un échec, donc
    # « libre », pour un sous-réseau justement occupé.
    local subnets
    subnets="$(docker network ls -q | while read -r reseau; do
        docker network inspect "$reseau" \
            --format '{{range .IPAM.Config}}{{println .Subnet}}{{end}}' 2>/dev/null
    done)"
    printf '%s\n' "$subnets" | awk -v vise="$1" '
        function entier(ip,   o) {
            split(ip, o, ".")
            return ((o[1] * 256 + o[2]) * 256 + o[3]) * 256 + o[4]
        }
        # Deux blocs se recouvrent dès que leurs adresses coïncident sur le
        # plus court de leurs deux préfixes. Comparé par division plutôt que
        # par « et » binaire : awk ne le connaît pas partout.
        function recouvre(a, la, b, lb,   bits) {
            bits = 2 ^ (32 - (la < lb ? la : lb))
            return int(a / bits) == int(b / bits)
        }
        BEGIN { split(vise, v, "/"); cible = entier(v[1]); longueur = v[2] + 0 }
        /\// {
            split($1, p, "/")
            if (recouvre(cible, longueur, entier(p[1]), p[2] + 0)) { pris = 1; exit }
        }
        END { exit pris ? 0 : 1 }
    '
}

premier_sous_reseau_libre() {
    # Deux déploiements sur la même machine ne peuvent pas partager un
    # sous-réseau : Docker refuse de créer le second réseau. On décale plutôt
    # que d'échouer, comme on décale un port déjà pris.
    local base="${1%%.*}" second
    second="$(printf '%s' "$1" | cut -d. -f2)"
    local essai
    for _ in $(seq 0 15); do
        essai="$base.$second.0.0/16"
        sous_reseau_occupe "$essai" || { printf '%s\n' "$essai"; return 0; }
        second=$((second + 1))
    done
    printf '%s\n' "$1"
}

port_occupe() {
    # Vrai si un processus écoute déjà sur ce port.
    if command -v ss >/dev/null; then
        ss -ltn 2>/dev/null | awk '{print $4}' | grep -qE "[:.]$1\$"
    else
        (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null && { exec 3>&-; return 0; } || return 1
    fi
}

premier_port_libre() {
    # Premier port libre à partir de celui donné, pour proposer un défaut
    # utilisable plutôt que de renvoyer l'utilisateur à ses recherches.
    local port="$1"
    while [ "$port" -lt 65535 ] && port_occupe "$port"; do
        port=$((port + 1))
    done
    printf '%s\n' "$port"
}

verifier_port() {
    # verifier_port <clé> <port> <libellé> -> écrit le port retenu
    #
    # Un port occupé n'est découvert qu'au démarrage des conteneurs si on ne
    # le vérifie pas ici : l'installation échouerait après avoir tout
    # construit, ce qui est le pire moment.
    local cle="$1" port="$2" libelle="$3"

    if [ "$MODE_UPDATE" = "1" ] || ! port_occupe "$port"; then
        printf '%s\n' "$port"
        return
    fi

    # Reconfiguration d'une installation en service : le port est occupé par
    # elle-même. Le déplacer parce qu'on le retrouve pris ferait changer
    # d'adresse à chaque passage du script, sans que personne l'ait demandé.
    if [ "$port" = "$(lire_secret "$REPERTOIRE/.env" "$4")" ]; then
        printf '%s\n' "$port"
        return
    fi

    alerte "Le port $port ($libelle) est déjà utilisé sur cette machine." >&2
    demander "$cle" "Port pour $libelle" "$(premier_port_libre "$port")"
}

# --------------------------------------------------------------------------
# Fichiers générés
# --------------------------------------------------------------------------
ecrire_compose() {
    local fichier="$1"

    cat > "$fichier" <<'COMPOSE'
# Fichier généré par install.sh — les modifications manuelles seront écrasées
# à la prochaine mise à jour. Pour personnaliser, utilisez un fichier
# docker-compose.override.yml à côté de celui-ci.
name: SONDYX_NOM_PROJET

# Environnement commun aux services applicatifs : une ancre plutôt qu'un
# copier-coller, pour qu'une variable ajoutée ne soit pas oubliée d'un côté.
#
# COLLECTE_INTEGREE : l'API relève les sondes elle-même. Le conteneur worker
# d'autrefois coûtait une pile Python complète — 94 Mo mesurés, quand l'API
# par-dessus n'en ajoute que 17. Un verrou consultatif PostgreSQL garantit
# qu'un seul processus collecte, même si un worker traîne encore.
x-backend-env: &backend-env
  COLLECTE_INTEGREE: ${COLLECTE_INTEGREE:-true}
  DATABASE_URL: postgresql+asyncpg://${POSTGRES_USER}:${POSTGRES_PASSWORD}@timescaledb:5432/${POSTGRES_DB}
  JWT_SECRET: ${JWT_SECRET}
  JWT_EXPIRE_MINUTES: ${JWT_EXPIRE_MINUTES:-720}
  FERNET_KEY: ${FERNET_KEY}
  ADMIN_USERNAME: ${ADMIN_USERNAME}
  ADMIN_PASSWORD: ${ADMIN_PASSWORD:-}
  ENV: ${ENV:-production}
  TZ: ${TZ:-Europe/Paris}
  RETENTION_RAW_DAYS: ${RETENTION_RAW_DAYS:-7}
  RETENTION_HISTORY_DAYS: ${RETENTION_HISTORY_DAYS:-365}

services:
  timescaledb:
    image: timescale/timescaledb:latest-pg16
    restart: unless-stopped
    environment:
      POSTGRES_USER: ${POSTGRES_USER}
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD}
      POSTGRES_DB: ${POSTGRES_DB}
      TZ: ${TZ:-Europe/Paris}
    volumes:
      - pgdata:/var/lib/postgresql/data
    ports:
      # Boucle locale uniquement : pratique pour psql et les sauvegardes,
      # jamais joignable depuis le réseau.
      - "127.0.0.1:${DB_PORT:-5432}:5432"
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U ${POSTGRES_USER} -d ${POSTGRES_DB}"]
      interval: 5s
      timeout: 5s
      retries: 10
    security_opt: [no-new-privileges:true]

  api:
    image: ${SONDYX_REGISTRY}/sondyx-api:${SONDYX_VERSION}
    restart: unless-stopped
    environment: *backend-env
    volumes:
      - mibs:/data/mibs
    # Le service tourne sous l'uid 10001, pas root. Ce sysctl autorise son
    # gid à ouvrir des sockets ICMP de type datagramme : le ping du balayage
    # réseau et des sondes fonctionne sans CAP_NET_RAW.
    sysctls:
      net.ipv4.ping_group_range: "10001 10001"
    ports:
      # L'API sert aussi l'interface : un seul port, un conteneur de moins.
      - "${WEB_PORT:-80}:8000"
    depends_on:
      timescaledb: {condition: service_healthy}
    security_opt: [no-new-privileges:true]

networks:
  # Sous-réseau figé. Une supervision surveille volontiers la machine hôte
  # elle-même, par l'adresse de passerelle du réseau Docker : l'agent SNMP
  # de l'hôte est configuré pour écouter sur cette adresse-là. Laissée au
  # choix de Docker, elle change dès que le réseau est recréé, et toutes les
  # sondes visant l'hôte tombent sans que rien n'ait été modifié.
  default:
    ipam:
      config:
        - subnet: SONDYX_SOUS_RESEAU

volumes:
  # Nommés : un « docker compose down » sans -v ne perd jamais rien.
  pgdata:
  mibs:
COMPOSE

    # Le nom du projet est posé après coup : le corps du compose est écrit
    # littéralement, sans quoi bash développerait ${POSTGRES_USER} et les
    # autres à l'écriture.
    sed -i "s/^name: SONDYX_NOM_PROJET$/name: $PROJET/;\
            s|SONDYX_SOUS_RESEAU|$SOUS_RESEAU|" "$fichier"

    local surcharge
    surcharge="$(dirname "$fichier")/docker-compose.override.yml"

    if [ "$MODE_LOCAL" != "1" ]; then
        # Retour au registre après un passage en --local : la surcharge
        # ferait reconstruire depuis des sources qui ne sont peut-être plus
        # là, et masquerait l'image qu'on vient de tirer. On ne retire que
        # la nôtre — l'utilisateur a le droit d'en avoir écrit une, le
        # compose l'y invite même.
        if [ -f "$surcharge" ] && head -n 1 "$surcharge" | grep -q "Généré par install.sh --local"; then
            info "Suppression de la surcharge de construction locale."
            rm -f "$surcharge"
        fi
    else
        # En développement, on construit depuis les sources plutôt que de
        # tirer des images qui n'existent pas encore sur le registre.
        [ -d "$SOURCES/backend" ] || echec "--local exige les sources à côté du script"
        # L'image contient l'interface : le Dockerfile du backend construit
        # le frontend et l'embarque, d'où le contexte à la racine.
        # Chemins absolus : le build a lieu depuis le répertoire
        # d'installation, où les sources ne se trouvent pas.
        cat > "$surcharge" <<OVERRIDE
# Généré par install.sh --local : construit les images depuis les sources.
services:
  api:
    build: {context: $SOURCES, dockerfile: backend/Dockerfile}
OVERRIDE
    fi
}

ecrire_env() {
    local fichier="$1"
    # Créé vide avec les bonnes permissions AVANT d'écrire quoi que ce soit :
    # sinon les secrets existeraient un instant en lecture pour tous.
    install -m 600 /dev/null "$fichier"

    cat > "$fichier" <<ENV
# Configuration de Sondyx — généré par install.sh le $(date -Iseconds)
# Ce fichier contient des secrets. Permissions 600, à ne jamais versionner.

# --- Images ---
COMPOSE_PROJECT_NAME=$PROJET
SONDYX_REGISTRY=$REGISTRY
SONDYX_VERSION=$VERSION

# --- Base de données ---
POSTGRES_USER=sondyx
POSTGRES_PASSWORD=$MDP_POSTGRES
POSTGRES_DB=sondyx
DB_PORT=$PORT_DB

# --- Secrets application ---
JWT_SECRET=$SECRET_JWT
JWT_EXPIRE_MINUTES=720
# ATTENTION : changer cette clé rend illisibles tous les identifiants déjà
# chiffrés (communautés SNMP, mots de passe WinRM, mot de passe SMTP).
FERNET_KEY=$CLE_FERNET

# --- Compte administrateur initial ---
# Créé au premier démarrage seulement, si aucun compte n'existe. Le mot de
# passe est effacé de ce fichier une fois le compte créé.
ADMIN_USERNAME=$ADMIN_NOM
ADMIN_PASSWORD=$ADMIN_MDP

# --- Réseau ---
WEB_PORT=$PORT_WEB

# --- Rétention de l'historique ---
# Mesures brutes : au-delà, seuls les agrégats subsistent.
RETENTION_RAW_DAYS=7
# Agrégats horaires : la profondeur d'historique réellement consultable.
RETENTION_HISTORY_DAYS=$RETENTION

# --- Divers ---
TZ=$FUSEAU
ENV=production
ENV
}


ecrire_scripts_sauvegarde() {
    local repertoire="$1"

    # --- Sauvegarde ------------------------------------------------------
    cat > "$repertoire/sondyx-backup.sh" <<'BACKUP'
#!/usr/bin/env bash
#
# Sauvegarde complète de Sondyx.
#
#   ./sondyx-backup.sh [répertoire] [--keep N]
#
# L'archive contient trois choses, et les trois sont nécessaires :
#   - le dump SQL (équipements, sondes, mesures, tableaux de bord) ;
#   - le contenu du volume des MIB importées ;
#   - le fichier .env.
#
# Le .env n'est pas un détail : le dump conserve les identifiants SNMP et
# WinRM **chiffrés**. Sans la clé Fernet du .env, une restauration rend une
# base complète dont aucune sonde ne collecte, et dont chaque identifiant est
# à ressaisir à la main.
#
set -euo pipefail

cd "$(dirname "$(readlink -f "$0")")"
[ -f .env ] || { echo "Aucun .env ici : lancez le script depuis le répertoire d'installation." >&2; exit 1; }
set -a
# shellcheck disable=SC1091
. ./.env
set +a

DESTINATION="./sauvegardes"
GARDER=14
while [ $# -gt 0 ]; do
    case "$1" in
        --keep) GARDER="${2:-14}"; shift 2 ;;
        *)      DESTINATION="$1"; shift ;;
    esac
done

mkdir -p "$DESTINATION"
HORODATAGE="$(date +%Y%m%d-%H%M%S)"
ARCHIVE="$DESTINATION/sondyx-$HORODATAGE.tar.gz"

TEMPO="$(mktemp -d)"
chmod 700 "$TEMPO"
trap 'rm -rf "$TEMPO"' EXIT

echo "[1/4] Base de données…"
# Format « custom » (-Fc) et non du SQL brut : c'est le seul que pg_restore
# sait rejouer entre timescaledb_pre_restore() et post_restore(), procédure
# qu'impose TimescaleDB. Un dump SQL rejoué avec --clean tente de supprimer
# les objets internes de l'extension et arrête le serveur en cours de route.
# Il est déjà compressé, d'où l'absence de gzip.
docker compose exec -T timescaledb \
    pg_dump -U "$POSTGRES_USER" -Fc "$POSTGRES_DB" > "$TEMPO/base.dump"

echo "[2/4] MIB importées…"
docker run --rm -v "${COMPOSE_PROJECT_NAME:-sondyx}_mibs":/donnees:ro -v "$TEMPO":/sortie alpine:3 \
    tar czf /sortie/mibs.tar.gz -C /donnees . 2>/dev/null

echo "[3/4] Configuration et secrets…"
cp .env "$TEMPO/env"

{
    echo "sondyx-sauvegarde 1"
    echo "date=$(date -Iseconds)"
    echo "version=${SONDYX_VERSION:-inconnue}"
    echo "machine=$(hostname)"
    echo "base=$(stat -c%s "$TEMPO/base.dump") octets"
    echo "empreintes:"
    (cd "$TEMPO" && sha256sum base.dump mibs.tar.gz env)
} > "$TEMPO/manifeste.txt"

echo "[4/4] Archive…"
tar czf "$ARCHIVE" -C "$TEMPO" manifeste.txt base.dump mibs.tar.gz env
# L'archive contient la clé de chiffrement et le mot de passe de la base :
# elle est aussi sensible que le .env lui-même.
chmod 600 "$ARCHIVE"

if [ "$GARDER" -gt 0 ]; then
    # shellcheck disable=SC2012
    ls -1t "$DESTINATION"/sondyx-*.tar.gz 2>/dev/null | tail -n "+$((GARDER + 1))" \
        | while read -r vieille; do rm -f "$vieille"; echo "  supprimée : $(basename "$vieille")"; done
fi

echo "Sauvegarde terminée : $ARCHIVE ($(du -h "$ARCHIVE" | cut -f1))"
BACKUP

    # --- Restauration ----------------------------------------------------
    cat > "$repertoire/sondyx-restore.sh" <<'RESTORE'
#!/usr/bin/env bash
#
# Restauration d'une sauvegarde Sondyx.
#
#   ./sondyx-restore.sh [--yes] sauvegardes/sondyx-20260828-120000.tar.gz
#
# Écrase la base et les MIB actuelles. Le .env de l'archive n'est PAS remis
# en place automatiquement : sur une machine où l'installation tourne déjà,
# le remplacer changerait le mot de passe de la base sous les pieds de
# PostgreSQL. Le script signale s'il diffère et laisse décider.
#
set -euo pipefail

# --yes : sans question. Une restauration est justement ce qu'on veut
# pouvoir scripter — reconstruction d'une machine, bascule sur un autre
# hôte, vérification périodique qu'une sauvegarde se relit vraiment. Sans
# cette option, le script attend indéfiniment une réponse que personne ne
# tape.
SANS_QUESTION=0
ARCHIVE=""
while [ $# -gt 0 ]; do
    case "$1" in
        --yes|-y) SANS_QUESTION=1; shift ;;
        *)        ARCHIVE="$1"; shift ;;
    esac
done
[ -f "$ARCHIVE" ] || { echo "Usage : $0 [--yes] <archive.tar.gz>" >&2; exit 1; }

repondre() {
    # repondre <question> <réponse par défaut en mode --yes>
    local reponse
    if [ "$SANS_QUESTION" = "1" ]; then reponse="$2"; else read -r -p "$1" reponse; fi
    [[ "$reponse" =~ ^[oOyY] ]]
}

cd "$(dirname "$(readlink -f "$0")")"
set -a
# shellcheck disable=SC1091
. ./.env
set +a

TEMPO="$(mktemp -d)"; chmod 700 "$TEMPO"
trap 'rm -rf "$TEMPO"' EXIT
tar xzf "$ARCHIVE" -C "$TEMPO"

echo "--- Contenu de l'archive ---"
sed -n '1,5p' "$TEMPO/manifeste.txt"

echo "--- Vérification de l'intégrité ---"
(cd "$TEMPO" && sha256sum -c --quiet <(grep -A3 '^empreintes:' manifeste.txt | tail -n +2)) \
    || { echo "Archive corrompue : les empreintes ne correspondent pas." >&2; exit 1; }
echo "  empreintes correctes"

# La clé Fernet doit correspondre, sinon les identifiants restaurés seront
# illisibles. On prévient avant d'écrire, pas après.
CLE_ARCHIVE="$(sed -n 's/^FERNET_KEY=//p' "$TEMPO/env")"
if [ "$CLE_ARCHIVE" != "${FERNET_KEY:-}" ]; then
    echo
    echo "ATTENTION : la clé de chiffrement de l'archive diffère de celle en place."
    echo "Les identifiants SNMP et WinRM restaurés seraient illisibles."
    echo "Reprenez FERNET_KEY depuis l'archive dans votre .env avant de continuer :"
    echo "  tar xzOf $ARCHIVE env | grep FERNET_KEY"
    # En mode --yes, on refuse : restaurer avec la mauvaise clé produit une
    # base complète dont aucun identifiant ne se déchiffre, et personne n'est
    # là pour lire l'avertissement.
    repondre "Continuer quand même ? (o/N) " "n" || exit 1
fi

echo
repondre "Écraser la base et les MIB actuelles ? (o/N) " "o" || { echo "Annulé."; exit 0; }

echo "[1/5] Arrêt de l'application…"
# La base reste debout : c'est elle qui reçoit la restauration. Arrêter
# l'API libère aussi ses connexions, sans quoi la base ne peut pas être
# recréée. « worker » n'existe plus par défaut, d'où le || true.
docker compose stop api
docker compose stop worker 2>/dev/null || true

psql_admin() { docker compose exec -T timescaledb psql -q -U "$POSTGRES_USER" "$@"; }

echo "[2/5] Recréation de la base…"
psql_admin -d postgres -c "DROP DATABASE IF EXISTS \"$POSTGRES_DB\" WITH (FORCE)"
psql_admin -d postgres -c "CREATE DATABASE \"$POSTGRES_DB\""

echo "[3/5] Base de données…"
# TimescaleDB impose cet encadrement : pre_restore suspend les tâches de
# fond et les contrôles de cohérence de l'extension, post_restore les
# rétablit. Sans lui, la restauration échoue et peut arrêter le serveur.
psql_admin -d "$POSTGRES_DB" -c "CREATE EXTENSION IF NOT EXISTS timescaledb"
psql_admin -d "$POSTGRES_DB" -c "SELECT timescaledb_pre_restore()"
docker compose exec -T timescaledb \
    pg_restore -U "$POSTGRES_USER" -d "$POSTGRES_DB" --no-owner --no-privileges \
    < "$TEMPO/base.dump" || echo "  (avertissements de pg_restore ignorés)"
psql_admin -d "$POSTGRES_DB" -c "SELECT timescaledb_post_restore()"

echo "[4/5] MIB importées…"
docker run --rm -v "${COMPOSE_PROJECT_NAME:-sondyx}_mibs":/donnees -v "$TEMPO":/entree alpine:3 \
    sh -c 'rm -rf /donnees/* && tar xzf /entree/mibs.tar.gz -C /donnees'

echo "[5/5] Redémarrage…"
docker compose up -d
echo "Restauration terminée. Vérifiez : docker compose logs -f api"
RESTORE

    chmod +x "$repertoire/sondyx-backup.sh" "$repertoire/sondyx-restore.sh"
}

# Les services tournent désormais sous l'uid 10001 et non plus en root. Un
# volume de MIB créé par une version antérieure appartient encore à root : le
# conteneur refuserait de démarrer. On le réaligne une fois pour toutes, sans
# rien supprimer.
approprier_volume_mibs() {
    local projet volume
    projet="$(basename "$1")"
    volume="${projet}_mibs"

    docker volume inspect "$volume" >/dev/null 2>&1 || return 0
    if docker run --rm -v "$volume:/v" --entrypoint sh alpine:3 \
        -c '[ "$(stat -c %u /v)" = "10001" ]' >/dev/null 2>&1; then
        return 0
    fi

    info "Volume des MIB : passage à l'utilisateur de service (uid 10001)."
    docker run --rm -v "$volume:/v" --entrypoint sh alpine:3 \
        -c 'chown -R 10001:10001 /v' >/dev/null \
        || alerte "Reprise des droits du volume $volume impossible ; le dépôt de MIB risque d'échouer."
}

planifier_sauvegarde() {
    local repertoire="$1" heure
    confirmer "sauvegarde_auto" "Programmer une sauvegarde quotidienne" "o" || return 0
    heure="$(demander "sauvegarde_heure" "Heure de la sauvegarde (0-23)" "3")"
    [[ "$heure" =~ ^[0-9]{1,2}$ ]] && [ "$heure" -lt 24 ] || heure=3

    # cron plutôt qu'un timer systemd : présent sur Debian, Ubuntu et RHEL,
    # et le fichier se lit et se retire d'un coup d'œil.
    cat > /etc/cron.d/sondyx-backup <<CRON
# Sauvegarde quotidienne de Sondyx — généré par install.sh
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
$((RANDOM % 60)) $heure * * * root $repertoire/sondyx-backup.sh >> $repertoire/sauvegardes/journal.log 2>&1
CRON
    chmod 644 /etc/cron.d/sondyx-backup
    mkdir -p "$repertoire/sauvegardes"
    chmod 700 "$repertoire/sauvegardes"
    ok "Sauvegarde quotidienne programmée à ${heure}h"
}

# --------------------------------------------------------------------------
# Déploiement
# --------------------------------------------------------------------------
attendre_demarrage() {
    local repertoire="$1" tentative=0
    info "Attente du démarrage (jusqu'à 180 s)…"
    while [ $tentative -lt 90 ]; do
        if docker compose -f "$repertoire/docker-compose.yml" --env-file "$repertoire/.env" \
             exec -T api python -c "import urllib.request as u; u.urlopen('http://localhost:8000/api/health/ready')" \
             >/dev/null 2>&1; then
            ok "Application prête"
            return 0
        fi
        tentative=$((tentative + 1))
        sleep 2
    done
    alerte "L'application n'a pas répondu dans le délai imparti."

    # Les deux causes qui reviennent, et que les journaux disent clairement :
    # sans ce tri, l'exploitant lit deux cents lignes pour trouver la ligne
    # qui compte.
    local journaux
    journaux="$(docker compose -f "$repertoire/docker-compose.yml" \
        --env-file "$repertoire/.env" logs --tail 200 api 2>/dev/null || true)"

    if printf '%s' "$journaux" | grep -q "password authentication failed"; then
        echec "PostgreSQL refuse le mot de passe.
   Le volume « ${PROJET}_pgdata » a été créé avec un autre POSTGRES_PASSWORD
   que celui du .env : PostgreSQL fixe ce mot de passe à la création et
   ignore la variable ensuite.
   Reprenez le .env d'origine, ou supprimez définitivement les données :
     docker volume rm ${PROJET}_pgdata ${PROJET}_mibs"
    fi
    if printf '%s' "$journaux" | grep -qi "fernet\|InvalidToken"; then
        echec "La clé Fernet ne correspond pas aux données chiffrées.
   Reprenez le .env d'origine : sans lui, les identifiants SNMP et WinRM
   enregistrés sont définitivement illisibles."
    fi

    info "Diagnostic : cd $repertoire && docker compose logs api"
    return 1
}

effacer_mot_de_passe_admin() {
    # Le compte est créé, le mot de passe n'a plus de raison de traîner sur le
    # disque. Un redémarrage ultérieur ne recrée aucun compte : la fonction de
    # démarrage ne s'exécute que si la base est vide d'utilisateurs.
    local fichier="$1"
    sed -i 's/^ADMIN_PASSWORD=.*/ADMIN_PASSWORD=/' "$fichier"
}

# --------------------------------------------------------------------------
# Programme principal
# --------------------------------------------------------------------------
usage() {
    sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
    exit 0
}

while [ $# -gt 0 ]; do
    case "$1" in
        --local)      MODE_LOCAL=1; shift ;;
        --update)     MODE_UPDATE=1; shift ;;
        --unattended) FICHIER_REPONSES="${2:-}"; shift 2 ;;
        --help|-h)    usage ;;
        *)            echec "Option inconnue : $1 (voir --help)" ;;
    esac
done

if [ -n "$FICHIER_REPONSES" ]; then
    [ -f "$FICHIER_REPONSES" ] || echec "Fichier de réponses introuvable : $FICHIER_REPONSES"
    # Format « clé=valeur », une par ligne. Lu sans eval : une valeur ne doit
    # jamais pouvoir exécuter quoi que ce soit.
    while IFS='=' read -r cle valeur; do
        [[ "$cle" =~ ^[[:space:]]*# ]] && continue
        [ -z "$cle" ] && continue
        REPONSES["$(echo "$cle" | tr -d '[:space:]')"]="$valeur"
    done < "$FICHIER_REPONSES"
fi

printf '%s\n' "$C_TITRE"
cat <<'BANNIERE'
   ____                 _
  / ___|  ___  _ __   __| |_   ___  __
  \___ \ / _ \| '_ \ / _` | | | \ \/ /
   ___) | (_) | | | | (_| | |_| |>  <
  |____/ \___/|_| |_|\__,_|\__, /_/\_\
                           |___/
  Supervision réseau auto-hébergée
BANNIERE
printf '%s   script d'"'"'installation %s\n' "$C_FIN" "$VERSION_SCRIPT"

verifier_prerequis

# --- Installation existante ---------------------------------------------
titre "Répertoire d'installation"
REPERTOIRE="$(demander "repertoire" "Répertoire d'installation" "$REPERTOIRE_DEFAUT")"
PROJET="$(demander "projet" "Nom du projet Compose" "$PROJET_DEFAUT")"
SOUS_RESEAU="$(demander "sous_reseau" "Sous-réseau Docker" \
    "$(premier_sous_reseau_libre "$SOUS_RESEAU_DEFAUT")")"

if [ -f "$REPERTOIRE/.env" ] && [ "$MODE_UPDATE" != "1" ]; then
    alerte "Une installation existe déjà dans $REPERTOIRE."
    info "Vos données (base et MIB) ne seront jamais touchées."
    CHOIX="$(demander "installation_existante" \
        "Que faire ? (mettre-a-jour / reconfigurer / annuler)" "mettre-a-jour")"
    case "$CHOIX" in
        mettre-a-jour) MODE_UPDATE=1 ;;
        reconfigurer)  ;;
        *)             info "Annulé."; exit 0 ;;
    esac
fi

mkdir -p "$REPERTOIRE"

# --- Mise à jour : rien à demander --------------------------------------
if [ "$MODE_UPDATE" = "1" ]; then
    # Le compose est réécrit : sans reprendre le sous-réseau en place, une
    # mise à jour le ramènerait au défaut et déplacerait la passerelle. Toutes
    # les sondes visant la machine hôte tomberaient, sans rien d'autre
    # changé — c'est exactement la panne que le sous-réseau figé évite.
    RESEAU_EN_PLACE="$(sed -n 's/^ *- subnet: *//p' "$REPERTOIRE/docker-compose.yml" 2>/dev/null | head -1)"
    [ -n "$RESEAU_EN_PLACE" ] && SOUS_RESEAU="$RESEAU_EN_PLACE"
    PROJET_EN_PLACE="$(sed -n 's/^name: *//p' "$REPERTOIRE/docker-compose.yml" 2>/dev/null | head -1)"
    [ -n "$PROJET_EN_PLACE" ] && PROJET="$PROJET_EN_PLACE"
    titre "Mise à jour"
    [ -f "$REPERTOIRE/.env" ] || echec "Aucune installation dans $REPERTOIRE"

    VERSION="$(demander "version" "Version à installer" "$VERSION_DEFAUT")"
    sed -i "s/^SONDYX_VERSION=.*/SONDYX_VERSION=$VERSION/" "$REPERTOIRE/.env"
    # Le compose est régénéré : c'est lui qui porte les nouveautés de
    # déploiement d'une version à l'autre.
    ecrire_compose "$REPERTOIRE/docker-compose.yml"
    ecrire_scripts_sauvegarde "$REPERTOIRE"

    cd "$REPERTOIRE"
    if [ "$MODE_LOCAL" = "1" ]; then
        docker compose build
    else
        docker compose pull
    fi
    approprier_volume_mibs "$REPERTOIRE"
    # --remove-orphans : une installation antérieure portait un conteneur
    # redis, un frontend et un worker, que le compose ne décrit plus. Sans
    # cela ils survivraient à la mise à jour — invisibles pour « up -d »,
    # bien réels dans la mémoire, et le vieux frontend continuerait de
    # servir une interface figée devant une API à jour.
    docker compose up -d --remove-orphans
    attendre_demarrage "$REPERTOIRE" || true

    titre "Mise à jour terminée"
    info "Version : $VERSION"
    info "Les données ont été conservées."
    exit 0
fi

# --- Questions ------------------------------------------------------------
titre "Configuration"

# Reconfiguration : les valeurs proposées sont celles en service, pas les
# valeurs d'usine. Repartir des défauts déplacerait l'installation à chaque
# passage du script.
PORT_WEB_ACTUEL="$(lire_secret "$REPERTOIRE/.env" WEB_PORT)"
PORT_DB_ACTUEL="$(lire_secret "$REPERTOIRE/.env" DB_PORT)"
PORT_WEB="$(demander "port_web" "Port web" "${PORT_WEB_ACTUEL:-$PORT_WEB_DEFAUT}")"
PORT_WEB="$(verifier_port "port_web_libre" "$PORT_WEB" "interface web" WEB_PORT)"

# PostgreSQL n'est exposé que sur la boucle locale, mais le port doit tout de
# même être libre : une base déjà installée sur la machine l'occupe souvent.
PORT_DB="$(verifier_port "port_db" "${PORT_DB_ACTUEL:-$PORT_DB_DEFAUT}" "base de données" DB_PORT)"

FUSEAU="$(demander "fuseau" "Fuseau horaire" "$FUSEAU_DEFAUT")"
RETENTION="$(demander "retention" "Rétention de l'historique, en jours" "$RETENTION_DEFAUT")"
[[ "$RETENTION" =~ ^[0-9]+$ ]] || echec "La rétention doit être un nombre de jours"

titre "Compte administrateur"
ADMIN_NOM="$(demander "admin_nom" "Identifiant" "$ADMIN_DEFAUT")"
ADMIN_MDP="$(demander_secret "admin_mdp" "Mot de passe (8 caractères minimum)")"

titre "Images"
REGISTRY="$(demander "registry" "Registre des images" "$REGISTRY_DEFAUT")"
VERSION="$(demander "version" "Version" "$VERSION_DEFAUT")"

# --- Secrets --------------------------------------------------------------
SECRETS_REPRIS=0
MDP_POSTGRES="$(secret_hex)"
SECRET_JWT="$(secret_hex)"
CLE_FERNET="$(cle_fernet)"

# Écrase les secrets fraîchement générés si des données existent déjà.
reprendre_secrets_existants

if [ "$SECRETS_REPRIS" = "0" ]; then
    titre "Génération des secrets"
    ok "Mot de passe de base, secret JWT et clé de chiffrement générés"
    info "Ils ne sont jamais affichés et vivent dans $REPERTOIRE/.env (permissions 600)."
fi

# --- Écriture -------------------------------------------------------------
titre "Écriture des fichiers"
ecrire_env "$REPERTOIRE/.env"
ecrire_compose "$REPERTOIRE/docker-compose.yml"
ecrire_scripts_sauvegarde "$REPERTOIRE"
ok "$REPERTOIRE/.env (600)"
ok "$REPERTOIRE/docker-compose.yml"
ok "$REPERTOIRE/sondyx-backup.sh et sondyx-restore.sh"

titre "Sauvegarde"
planifier_sauvegarde "$REPERTOIRE"

# --- Déploiement ----------------------------------------------------------
titre "Déploiement"
cd "$REPERTOIRE"
if [ "$MODE_LOCAL" = "1" ]; then
    info "Mode local : construction depuis les sources."
    docker compose build
else
    docker compose pull
fi
approprier_volume_mibs "$REPERTOIRE"
docker compose up -d --remove-orphans

if attendre_demarrage "$REPERTOIRE"; then
    effacer_mot_de_passe_admin "$REPERTOIRE/.env"
fi

# --- Récapitulatif --------------------------------------------------------
ADRESSE="$(hostname -I 2>/dev/null | awk '{print $1}')"
[ -z "$ADRESSE" ] && ADRESSE="localhost"
URL="http://$ADRESSE"
[ "$PORT_WEB" != "80" ] && URL="$URL:$PORT_WEB"

titre "Installation terminée"
cat <<RECAP
   Interface        $URL
   Identifiant      $ADMIN_NOM
   Mot de passe     celui que vous venez de saisir (effacé du fichier .env)
   Licence          édition Free — 50 sondes

   Commandes utiles, depuis $REPERTOIRE :
     docker compose logs -f api      journaux de l'API
     docker compose ps               état des services
     docker compose restart          redémarrage
     bash install.sh --update        mise à jour (données conservées)

   Sauvegarde :
     ./sondyx-backup.sh              archive complète (base + MIB + secrets)
     ./sondyx-restore.sh <archive>   restauration

   Ne lancez jamais « docker compose down -v » : le -v détruit les volumes,
   donc toute la base et les MIB importées.
RECAP
