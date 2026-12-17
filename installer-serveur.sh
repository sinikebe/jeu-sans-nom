#!/usr/bin/env bash
# Installation et mise à jour du serveur de classements de Jeu sans nom.
#
#   curl -fsSLO https://raw.githubusercontent.com/sinikebe/jeu-sans-nom/main/installer-serveur.sh
#   sudo bash installer-serveur.sh classements.exemple.org [main|dev] [--role main|dev|features]
#
# Sans --role, installer les trois services. Le canal source (main par
# défaut, ou dev pour tester un nouveau gestionnaire) est indépendant du rôle.
# Seuls les gestionnaires sélectionnés sont mis à jour. Caddy et les outils
# sont communs à la machine. Les instances gardent leur propre base.
set -euo pipefail
# Fichiers lisibles par les comptes des rôles (configuration, gestionnaire, Python),
# même sous un root à umask restrictif.
umask 022

UV_VERSION=0.11.32
CADDY_VERSION=2.11.6
PYTHON_VERSION=3.13
CATALOGUE=${CATALOGUE:-https://raw.githubusercontent.com/sinikebe/jeu-sans-nom/main/servers.json}
PREFIXE_PAQUETS=https://github.com/sinikebe/jeu-sans-nom/releases/download/

declare -A UV_SHA256=(
    [x86_64]=aab924fd522efd06f1c5f3b93a243864fc453132c94b2dc49f1371b528a4b967
    [aarch64]=4d4fa08d95b06642e5800df6a22bd71455f23f988269e18da2847971d8c0bf31
)
declare -A CADDY_SHA512=(
    [amd64]=422771007d505ea97efd1177a4905b2c1a471cd426668f2ace3bcda3d8e30b11f9b1610bfb02c6ad60f2a795f56124f2f5eec6409c17d5a0dd4c21a11375fb94
    [arm64]=bd228ea44b6b95720a0c2d7b62886e99cb4a0b05356fe6e058c4a155618c913377b18e686839ae7fcc6c2c05aea2d549fa91f25aa3ef8d43cdead117259577ed
)

CODE=/opt/serveur
DONNEES=/var/lib/serveur
GESTIONNAIRE=$CODE/gestionnaire
CONFIG=/etc/serveur/superviseur.toml
export UV_PYTHON_INSTALL_DIR=$CODE/python
export UV_CACHE_DIR=/var/cache/serveur/uv
export UV_PYTHON=$PYTHON_VERSION
export UV_PYTHON_PREFERENCE=only-managed

etape() { printf '\n==> %s\n' "$*"; }
erreur() { printf 'Erreur : %s\n' "$*" >&2; exit 1; }

domaine=${1:-}
[[ $domaine =~ ^[a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])?$ && $domaine == *.* ]] \
    || erreur "usage : sudo bash $0 <domaine> [main|dev] [--role main|dev|features]"
shift
canal_source=main
if [[ ${1:-} == main || ${1:-} == dev ]]; then
    canal_source=$1
    shift
fi
roles=(main dev features)
if (( $# )); then
    [[ $# == 2 && $1 == --role && ${2:-} =~ ^(main|dev|features)$ ]] \
        || erreur "rôle invalide, utiliser --role main, --role dev ou --role features"
    roles=("$2")
fi
[[ $(id -u) -eq 0 ]] || erreur "lancer le script avec sudo"
command -v systemctl >/dev/null || erreur "systemd est requis"
for outil in curl tar sha256sum sha512sum setpriv systemd-tmpfiles flock; do
    command -v "$outil" >/dev/null || erreur "$outil est requis"
done
case $(uname -m) in
    x86_64) uv_arch=x86_64 caddy_arch=amd64 ;;
    aarch64 | arm64) uv_arch=aarch64 caddy_arch=arm64 ;;
    *) erreur "architecture non prise en charge : $(uname -m)" ;;
esac

# Deux installations ne doivent pas modifier les liens ou Caddy simultanément.
exec 9>/run/installer-serveur.lock
flock -n 9 || erreur "une installation est déjà en cours"
if [[ -f /etc/systemd/system/superviseur.service || -f /etc/systemd/system/serveur@.service ]]; then
    erreur "ancienne installation détectée. Migrer les unités et les droits des bases hors ligne avant d’installer les rôles."
fi

temp=$(mktemp -d)
trap 'rm -rf "$temp"' EXIT

verifier() { # algo empreinte fichier
    echo "$2  $3" | "$1sum" --check --quiet - || erreur "empreinte inattendue pour $(basename "$3")"
}

etape "uv $UV_VERSION"
if [[ $(/usr/local/bin/uv --version 2>/dev/null) != "uv $UV_VERSION"* ]]; then
    archive=uv-$uv_arch-unknown-linux-gnu.tar.gz
    curl -fsSL --retry 3 -o "$temp/$archive" "https://github.com/astral-sh/uv/releases/download/$UV_VERSION/$archive"
    verifier sha256 "${UV_SHA256[$uv_arch]}" "$temp/$archive"
    tar -xzf "$temp/$archive" -C "$temp" --strip-components=1
    install -m 0755 "$temp/uv" /usr/local/bin/uv
fi

etape "Caddy $CADDY_VERSION"
if [[ $(/usr/local/bin/caddy version 2>/dev/null) != "v$CADDY_VERSION"* ]]; then
    archive=caddy_${CADDY_VERSION}_linux_$caddy_arch.tar.gz
    curl -fsSL --retry 3 -o "$temp/$archive" "https://github.com/caddyserver/caddy/releases/download/v$CADDY_VERSION/$archive"
    verifier sha512 "${CADDY_SHA512[$caddy_arch]}" "$temp/$archive"
    tar -xzf "$temp/$archive" -C "$temp" caddy
    install -m 0755 "$temp/caddy" /usr/local/bin/caddy
fi

etape "Utilisateurs et dossiers"
getent group caddy >/dev/null || groupadd --system caddy
id caddy >/dev/null 2>&1 || useradd --system --gid caddy --home-dir /var/lib/caddy --create-home --shell /usr/sbin/nologin caddy
for role in "${roles[@]}"; do
    compte=serveur-$role
    getent group "$compte" >/dev/null || groupadd --system "$compte"
    id "$compte" >/dev/null 2>&1 || useradd --system --gid "$compte" --home-dir "$DONNEES" --no-create-home --shell /usr/sbin/nologin "$compte"
    install -d -m 0755 "$GESTIONNAIRE/$role"
done
install -d -m 0755 "$CODE" "$GESTIONNAIRE/versions" /etc/serveur /etc/caddy
# Dossiers root : seul `donnees/` de chaque canal
# appartient à l’utilisateur du rôle (créé par le gestionnaire).
install -d -m 0755 "$DONNEES" "$DONNEES/canaux" "$CODE/canaux"
install -d -m 0700 "$DONNEES/superviseur" "$UV_CACHE_DIR"

etape "Python $PYTHON_VERSION"
uv python install "$PYTHON_VERSION"

etape "Dernier paquet serveur de $canal_source"
# Lecture du catalogue public et vérification de l’empreinte du paquet.
uv run --no-project --quiet python -I - "$CATALOGUE" "$PREFIXE_PAQUETS" "$temp" "$canal_source" > "$temp/paquet" <<'PY'
import hashlib, json, sys, urllib.request
catalogue, prefixe, dossier, canal = sys.argv[1:]
def lire(url):
    with urllib.request.urlopen(url, timeout=60) as reponse:
        return reponse.read()
etat = json.loads(lire(catalogue))
if type(etat.get("schema")) is not int or etat["schema"] != 1:
    sys.exit("Format de servers.json inconnu")
canal_publie = etat["channels"].get(canal)
if not canal_publie:
    sys.exit(f"Aucun paquet serveur publié pour {canal} pour le moment")
paquet = canal_publie["target"]
build = paquet["build"]
url = f"{prefixe}jsn-{canal}-{build}/serveur.tar.gz"
if canal_publie["branch"] != canal or type(build) is not int or build <= 0 or paquet["package"] != url:
    sys.exit("Canal ou URL du gestionnaire incohérent")
if type(paquet["contract"]) is not int or paquet["contract"] < 3:
    sys.exit("Ce gestionnaire est antérieur à servers.json. Choisir un canal plus récent.")
contenu = lire(url)
if len(contenu) != paquet["size"] or hashlib.sha256(contenu).hexdigest() != paquet["sha256"]:
    sys.exit("Empreinte du paquet serveur inattendue")
with open(f"{dossier}/serveur.tar.gz", "wb") as sortie:
    sortie.write(contenu)
print(build)
PY
build=$(<"$temp/paquet")
[[ $build =~ ^[0-9]+$ ]] || erreur "numéro de build illisible"

etape "Gestionnaire (build $build de $canal_source)"
version=$GESTIONNAIRE/versions/$build
if [[ ! -f $version/.pret ]]; then
    rm -rf "$version"
    install -d "$version"
    tar -xzf "$temp/serveur.tar.gz" -C "$version" --no-same-owner
    # Dépendances verrouillées seulement, sans rien construire : le code est
    # rendu importable par un fichier .pth (comme pour les instances).
    UV_PROJECT_ENVIRONMENT=$version/.venv uv sync --frozen --no-dev --no-install-project --no-build --project "$version"
    sites=("$version"/.venv/lib/python3*/site-packages)
    echo "$version/src" > "${sites[0]}/serveur-src.pth"
    echo "installé par installer-serveur.sh" > "$version/.pret"
fi
[[ -f $version/deploiement/superviseur@.service ]] \
    || erreur "ce paquet précède la gestion des rôles. Choisir un canal source plus récent."

etape "Configuration"
if [[ ! -f $CONFIG ]]; then
    install -m 0644 /dev/null "$CONFIG"
    cat > "$CONFIG" <<TOML
# Configuration du superviseur. Aucun secret : le catalogue et les paquets sont publics.
domaine = "$domaine"
catalogue = "$CATALOGUE"

[environnement_uv]
UV_PYTHON_INSTALL_DIR = "$UV_PYTHON_INSTALL_DIR"
UV_CACHE_DIR = "$UV_CACHE_DIR"
UV_PYTHON = "$PYTHON_VERSION"
UV_PYTHON_PREFERENCE = "only-managed"
TOML
else
    echo "$CONFIG existe déjà : conservé."
fi
# Configuration fixe de Caddy, fournie par le gestionnaire : une route par
# canal vers son socket, sans port ni rechargement par la suite.
"$version/.venv/bin/python" -P -m serveur caddyfile --config "$CONFIG" > "$temp/Caddyfile"
/usr/local/bin/caddy validate --config "$temp/Caddyfile" --adapter caddyfile
install -m 0644 "$temp/Caddyfile" /etc/caddy/Caddyfile

etape "Services systemd"
install -m 0644 "$version/deploiement/caddy.service" /etc/systemd/system/caddy.service
systemctl daemon-reload
systemctl enable --now caddy.service
systemctl reload-or-restart caddy.service

installer_unites() {
    local source=$1
    install -m 0644 "$source/deploiement/superviseur@.service" "/etc/systemd/system/$unite"
    sed "s/__ROLE__/$role/g" "$source/deploiement/serveur@.service" > "$temp/instance"
    install -m 0644 "$temp/instance" "/etc/systemd/system/serveur-$role@.service"
    sed "s/__ROLE__/$role/g" "$source/deploiement/serveur.tmpfiles" > "$temp/sockets"
    install -m 0644 "$temp/sockets" "/etc/tmpfiles.d/serveur-$role.conf"
    systemd-tmpfiles --create "/etc/tmpfiles.d/serveur-$role.conf"
}

# Un rôle à la fois. Seul le gestionnaire redémarre, ses instances restent en service.
activer_role() (
    unite=superviseur@$role.service
    lien=$GESTIONNAIRE/$role
    essai=/run/systemd/system/$unite.d/49-essai.conf
    if [[ -e $lien/current && ! $lien/current -ef $version ]]; then
        ancienne=$(readlink -e "$lien/current")
        # La commande d’essai vient de la même unité que le lancement permanent.
        commande=$(sed -n "s|^ExecStart=/opt/serveur/gestionnaire/%i/current/|$version/|p" \
            "$version/deploiement/superviseur@.service")
        [[ -n $commande && $commande != *$'\n'* ]] || erreur "commande du gestionnaire inconnue"
        # Le lien stable reste utilisable au redémarrage.
        # L’essai utilise le vrai service, son compte et le verrou de son rôle.
        retour() {
            trap - EXIT
            echo "Échec de l’activation de $role (build $build), retour à $ancienne" >&2
            systemctl stop "$unite" || true
            rm -f "$essai"
            installer_unites "$ancienne"
            systemctl daemon-reload
            systemctl restart "$unite"
            systemctl is-active --quiet "$unite"
            exit 1
        }
        trap retour EXIT
        install -d -m 0755 "${essai%/*}"
        cat > "$essai" <<EOF
[Service]
Type=notify
Restart=no
TimeoutStartSec=60
ExecStart=
ExecStart=$commande --essai $lien/current
EOF
        systemctl daemon-reload
        [[ $(systemctl show "$unite" --property=Type --value) == notify ]] \
            || erreur "essai systemd non chargé"
        # Attend READY=1, envoyé après lecture de toutes les opérations du rôle.
        systemctl restart "$unite"
        rm -f "$essai"
        installer_unites "$version"
        systemctl daemon-reload
        systemctl enable "$unite"
        systemctl is-active --quiet "$unite"
        ln -sfn "../versions/$build" "$lien/.current.tmp"
        mv -T "$lien/.current.tmp" "$lien/current"
        trap - EXIT
    else
        # Première installation ou relance à version identique, y compris les
        # paquets publiés avant l’introduction du mode --essai.
        rm -f "$essai"
        installer_unites "$version"
        ln -sfn "../versions/$build" "$lien/.current.tmp"
        mv -T "$lien/.current.tmp" "$lien/current"
        systemctl daemon-reload
        systemctl enable "$unite"
        if [[ $(cat "$lien/demarre" 2>/dev/null) != "$build" ]] || ! systemctl is-active --quiet "$unite"; then
            systemctl restart "$unite"
        fi
    fi
    echo "$build" > "$lien/.demarre.tmp"
    mv -T "$lien/.demarre.tmp" "$lien/demarre"
)

for role in "${roles[@]}"; do
    activer_role
done

# Garder les trois dernières versions et toute version encore utilisée par un rôle.
find "$GESTIONNAIRE/versions" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort -rn | tail -n +4 \
    | while read -r ancien; do
        [[ $ancien =~ ^[0-9]+$ ]] || continue
        dossier=$GESTIONNAIRE/versions/$ancien
        for role in main dev features; do
            [[ $GESTIONNAIRE/$role/current -ef $dossier ]] && continue 2
            [[ $(cat "$GESTIONNAIRE/$role/demarre" 2>/dev/null) == "$ancien" ]] && continue 2
        done
        rm -rf "$dossier"
    done

etape "Terminé"
echo "Gestionnaires installés (build $build de $canal_source) : ${roles[*]}"
for role in "${roles[@]}"; do
    echo "  journalctl -u superviseur@$role -f"
done
echo "Contrôle des publications toutes les 5 minutes. Health check : https://$domaine/<canal>/health"
