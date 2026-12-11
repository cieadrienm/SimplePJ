# Changelog — SimplePJ

## [1.2.2] — 2026-12-11
- Protocole & fiabilité plateau 24 h : préservation des réponses autoritatives (`AVMT ?`, `POWR ?`, `INPT ?`) lors des commandes groupées (`executeBatch`), garde d'époque par projecteur empêchant un sondage en retard d'écraser un ordre de volet ou de ressusciter un projecteur supprimé, déduplication des sondages en vol et écriture préférences uniquement sur changement réel.
- Optique & découverte : validation stricte du handshake `ESC/VP.net` (`0x20`) et rejet des réponses `ERR` Epson, prise en compte du nombre de pas dans le repli HTTP Optoma, reprise sur `EINTR` dans les sockets `OptomaClient`, parsing `PJLINK` insensible à la casse (en préservant la casse du sel MD5), lecture de la table ARP bornée par délai (jamais bloquante), cache des interfaces réseau et du compteur ProjectorManager hors fil principal SwiftUI.
- API HTTP, OSC & fichiers : validation IPv4 et bornes de port (`1...65535`) sur `POST /v1/projectors` (`400 Bad Request`), support des arguments flottants pour les pas Lens Shift OSC (`/1/lens up 3.0`), préservation des entrées connues lors d'une redécouverte `authRequired`, échappement `\r` en CSV et alerte explicite à l'ouverture d'un fichier binaire non reconnu.
- Interface & ergonomie studio (`G46`, `G53`, `G54`) : badge d'état `VEILLE` / `STBY` cohérent pour les projecteurs en veille (cartes et tableau), colonnes Tableau défilables horizontalement en fenêtre compacte `1024×680`, pilules de télémétrie adaptatives dans la barre maîtresse (`ViewThatFits`), tuiles d'entrées et en-tête optique sans troncature, chiffres tabulaires `.monospacedDigit()` généralisés, `.accessibilityLabel` + info-bulles raccourcis sur tous les contrôles icônes, et fermeture `Échap` sur toutes les feuilles.

## [1.2.0] — 2026-12-11
- Correctif sécurité plateau : le bouton « Fermer le volet (Noir) plutôt » dans la confirmation de mise en veille ferme désormais effectivement les volets des projecteurs ciblés.
- Protocole PJLink : préservation indépendante des canaux vidéo/audio lors des commandes `AVMT 10/11/20/21`, absence d'écrasement optimiste en cas d'erreur `ERR1–ERR4`, reprise sur `EINTR` dans les boucles `poll()` et nettoyage de `IRES=0`.
- Serveur HTTP `/v1`, OSC, Optique & MCP : gestion des requêtes POST fragmentées en plusieurs paquets TCP, envoi complet par boucle (`sendAll` + `SO_NOSIGPIPE`/`SO_SNDTIMEO`) sur HTTP `/v1` et `OptomaClient` (Panasonic/Epson/Optoma), rejet des flottants `NaN`/`Inf` et chaînes tronquées dans `OSCCodec`, encodage URL de `simplepj_snapshot`, et cohérence stricte du compteur/filtre `volet fermé` (excluant les projecteurs en veille).
- Mises à jour (`SimpleUpdater`, G83) : comparaison SemVer des pré-versions (`1.2.0 > 1.2.0-beta.1`) et script de remplacement atomique (`set -eu`, attente PID bornée, staging `.new` + sauvegarde `.bak` avec rollback automatique).
- Édition & clavier : restauration des raccourcis standard Couper/Copier/Coller (`⌘X`/`⌘C`/`⌘V`) dans tous les champs texte (`⇧⌘C` pour copier les IP, `⌥⌘A` pour sélectionner tout le parc), et protection des flèches Lens Shift lorsqu'une fenêtre secondaire ou feuille est active.
- Performance (G42) : arrêt complet du timer de surveillance lorsque le parc est vide (0 % CPU au repos).
- Interface & bilinguisme : suppression des troncatures dans l'inspecteur droit, la vue Liste, la barre latérale et le guide OSC ; formatage décimal des latences adapté au français (`,`) et à l'anglais (`.`) ; ajout de `--help` et `--view settings` ; tournures impersonnelles (G55) et lien `adrien-m.net/software` dans le `README.md`.

## [1.0.0] — 2026-10-25
- Première version de **SimplePJ** (**cie Adrien M**).
- Protocole **PJLink Classe 1 & Classe 2** complet (TCP & UDP `:4352`) avec authentification MD5 (`PJLINK 1`), reconnexion transparente et déverrouillage automatique des mots de passe d'usine courants.
- Découverte réseau ultra-rapide par scan TCP `:4352` parallèle, broadcast UDP `%2SRCH` et résolution MAC via table ARP + Wake-on-LAN.
- Interface macOS native sombre : vue **Plateau** (cartes tactiles avec faisceau optique, volet, alimentation, gel, entrées nommées `INNM`, signal `IRES`, heures lampe/filtre et diagnostic 6 capteurs `ERST`), vue **Liste** triable, **Barre maîtresse de plateau**, groupes par `#tags`, inspecteur détaillé et console protocole en direct.
- Simulateur de plateau intégré (4 vidéoprojecteurs PJLink Classe 2 sur `127.0.0.1`).
- Pilotage externe **OSC UDP** (`:9130`), **API HTTP JSON** (`127.0.0.1:17930/v1`) et ligne de commande (`--discover`, `--cmd`, `--self-test`, `--snapshot`).
