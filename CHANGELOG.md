# Changelog — SimplePJ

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
