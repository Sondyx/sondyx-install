# Installer Sondyx

Supervision réseau auto-hébergée (SNMP / WinRM).

```bash
curl -fsSLO https://get.sondyx.com/install.sh
sudo bash install.sh
```

Le script vérifie les prérequis, pose ses questions avec des valeurs par
défaut, génère seul les secrets, écrit le `docker-compose.yml` et démarre
l'application. Aucun code source n'est téléchargé : les images sont déjà
construites.

## Prérequis

- Debian, Ubuntu ou RHEL — architecture x86_64 ou arm64
- Docker et le plugin Compose (le script propose de les installer)
- Le port 80 libre, ou un autre port de votre choix

## Options

| Option | Effet |
|---|---|
| `--update` | met à jour sans rien demander ; les volumes ne sont jamais touchés |
| `--unattended FICHIER` | lit les réponses dans un fichier `clé=valeur` |
| `--local` | construit depuis les sources plutôt que de tirer les images |

Le script est réexécutable sans danger : il détecte une installation existante
et propose de mettre à jour, reconfigurer ou annuler.

## Vérifier le script avant de l'exécuter

Exécuter un script en `sudo` sans le lire n'est jamais une bonne idée. Le
contenu de ce dépôt est exactement ce que sert `get.sondyx.com` :

```bash
curl -fsSL https://get.sondyx.com/install.sh | less
```

## Licence

Sondyx est un logiciel propriétaire. Ce dépôt ne contient que le script
d'installation ; le code source n'est pas public.
