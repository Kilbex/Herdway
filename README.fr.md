# Herdway

**Retrouvez la session qui a modifié un fichier. Voyez le quota restant. Poursuivez le travail dans un autre agent.**

Herdway est une application macOS native pour **Claude Code, Codex, Antigravity, Cursor, OpenCode et Copilot CLI**. Elle lit les journaux que vos outils conservent déjà sur votre Mac. Vous pouvez rechercher à travers vos projets, passer en revue les modifications inachevées et diagnostiquer des problèmes de configuration sans créer de compte Herdway.

[![CI](https://github.com/Kilbex/Herdway/actions/workflows/ci.yml/badge.svg)](https://github.com/Kilbex/Herdway/actions/workflows/ci.yml)
[![Dernière version](https://img.shields.io/github/v/release/Kilbex/Herdway?label=Download&color=167963)](https://github.com/Kilbex/Herdway/releases/latest)
[![Licence MIT](https://img.shields.io/badge/license-MIT-167963)](LICENSE)
![macOS 14.5 ou ultérieur](https://img.shields.io/badge/macOS-14.5%2B-252936)
![Swift 6](https://img.shields.io/badge/Swift-6-e6532c)

[English](README.md) · [简体中文](README.zh-CN.md) · [繁體中文](README.zh-TW.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Español](README.es.md) · Français · [Deutsch](README.de.md)

[Télécharger](#télécharger) · [Compiler sur votre Mac](#compiler-sur-votre-mac) · [Essayer un relais](#essayer-un-relais) · [Explorer l'application](#explorer-lapplication) · [Confidentialité](#confidentialité-et-autorisations) · [Outils en ligne de commande](#outils-en-ligne-de-commande)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/overview-dark.png">
  <img src="docs/assets/overview-light.png" alt="Vue d'ensemble de Herdway affichant les sessions de codage récentes, le quota restant et un problème de configuration" width="100%">
</picture>

*Vue d'ensemble avec des données synthétiques. Dans cet exemple, il reste 12 % à Claude Code sur une fenêtre, tandis que Codex dispose encore de 59 % de son quota hebdomadaire.*

## Essayer un relais

Supposez que Claude Code atteigne sa limite en plein milieu d'un correctif. La personne ou l'agent qui prend le relais doit savoir quels fichiers ont changé et quels tests restent à exécuter.

1. Ouvrez **Sessions** et sélectionnez **Interrompue par une limite (Ended on a limit)**. Choisissez la conversation et vérifiez sa dernière réponse, les modifications enregistrées et l'état Git actuel.
2. Dans **Projets → Mémoire et notes (Projects → Memory & notes)**, vérifiez **Ce que reçoit l'agent suivant… (What the next agent gets…)** pour ce dossier. Activez les notes de travail et connectez l'agent destinataire si besoin.
3. Depuis la session terminée, choisissez **Continuer dans Codex (Continue in Codex)**. Passez en revue le prompt proposé, ajoutez les vérifications restantes puis choisissez **Copier (Copy)** ou **Ouvrir dans Terminal (Open in Terminal)**.
4. Lorsque vous choisissez Terminal, la nouvelle session démarre dans le même dossier. Demandez à l'agent de vérifier la note par rapport à l'arbre de travail avant d'éditer.

La fonction Continuer est disponible pour les sessions prises en charge lorsqu'un client Claude Code, Codex ou Antigravity est installé. Pour rester dans la conversation d'origine, utilisez **Reprendre dans Terminal (Resume in Terminal)** lorsqu'elle est disponible.

## Télécharger

Téléchargez directement l'image disque universelle pour macOS (**Apple silicon et Intel**, **macOS 14.5 ou ultérieur**) depuis [GitHub Releases](https://github.com/Kilbex/Herdway/releases/latest) :

1. Téléchargez **`Herdway-2.3.0.dmg`** et **`SHA256SUMS.txt`** depuis la [dernière version](https://github.com/Kilbex/Herdway/releases/latest), puis vérifiez l'empreinte si souhaité :

   ```sh
   shasum -a 256 -c SHA256SUMS.txt
   ```

2. Ouvrez le fichier DMG et glissez **Herdway** dans **Applications**.
3. Éjectez l'image disque et lancez **Herdway** depuis **Applications**.

**Premier lancement (signature ad-hoc, sans notarisation Apple) :** Une somme SHA-256 vérifie l'intégrité des octets téléchargés, pas une notarisation Apple. Si macOS bloque l'application au premier lancement, cliquez sur **Terminé (Done)**, ouvrez **Réglages Système → Confidentialité et sécurité (System Settings → Privacy & Security)**, descendez jusqu'à **Sécurité (Security)** et cliquez sur **Ouvrir quand même (Open Anyway)** (depuis macOS 15 Sequoia, `Control-click → Ouvrir` ne contourne plus Gatekeeper). Vous pouvez également supprimer l'attribut de quarantaine dans Terminal après l'installation :

```sh
xattr -dr com.apple.quarantine /Applications/Herdway.app
```

Comme une signature ad-hoc change à chaque compilation, macOS peut redemander l'accès aux dossiers Bureau, Documents et Téléchargements après une mise à jour ; pour conserver ces autorisations d'une version à l'autre, compilez et signez localement ci-dessous. Les binaires GitHub Releases ne comportent pas de flux de mise à jour intégré : utilisez **Watch → Custom → Releases** pour suivre les nouvelles versions.

## Compiler sur votre Mac

Herdway fonctionne sur **macOS 14.5 ou ultérieur**. Pour compiler depuis les sources, utilisez **Xcode 27.1**, Git et Python 3.11 ou ultérieur accessible via `python3`. Le projet Xcode est versionné dans le dépôt.

Si le compilateur Swift plante lors de la compilation de la cible arm64 Release avec Xcode 26.6, passez à Xcode 27.1. Exécutez `xcodebuild -version` pour vérifier la version utilisée par votre terminal.

Dans le répertoire où vous souhaitez conserver les sources, clonez les quatre dépôts **côte à côte**. Xcode résout les trois bibliothèques par chemin relatif.

```sh
git clone https://github.com/Kilbex/Herdway.git
git clone https://github.com/Kilbex/MemoPier.git
git clone https://github.com/Kilbex/MCPTare.git
git clone https://github.com/Kilbex/QuotaPier.git

cd Herdway
python3 -B ../MemoPier/tools/prepare-build.py
xcodebuild -project Herdway.xcodeproj -scheme Herdway \
  -configuration Release -derivedDataPath build/DerivedData \
  CODE_SIGN_IDENTITY=- build
open build/DerivedData/Build/Products/Release/Herdway.app
```

Cela crée une application signée en mode ad-hoc dans le dépôt cloné. Vous pouvez l'essayer sans rien installer dans `/Applications`. L'écran d'accueil explique l'accès local avant la première analyse.

<details>
<summary>Installer, signer ou empaqueter votre propre compilation</summary>

- Exécutez `tools/install.sh --restart` pour compiler, installer dans `/Applications` et rouvrir Herdway. L'installeur peut remplacer une copie existante.
- Exécutez `tools/signing.sh` pour lister les identités disponibles. Si vous disposez d'un certificat de développement local, `tools/signing.sh pin` enregistre votre choix dans le fichier ignoré `Config/Signing.local.xcconfig`. Une identité stable aide macOS à conserver les autorisations d'accès aux dossiers d'une compilation à l'autre.
- Exécutez `python3 -B tools/memory_release.py check` pour comparer MemoPier aux [entrées épinglées](Config/MemoPier.lock.json). S'ils diffèrent, basculez sur la révision MemoPier consignée avant l'empaquetage.
- `tools/make_dmg.sh` crée une image disque sous `dist/`. Les compilations locales ad-hoc ne bénéficient pas de la notarisation Apple.

</details>

## Explorer l'application

Appuyez sur **⌘K** pour accéder rapidement à une session, un projet, une compétence ou une commande. Appuyez sur **⌘?** pour ouvrir le guide intégré.

| Vue | Raccourci | Première vérification utile |
| --- | --- | --- |
| Vue d'ensemble (Overview) | `⌘1` | Ouvrez **Quotas** pour consulter les heures de réinitialisation et la fraîcheur des relevés, ou **Utilisation (Usage)** pour les totaux quotidiens et les estimations au tarif API. |
| Diagnostic (Doctor) | `⌘2` | Repérez un exécutable manquant, un hook lent ou une compétence invisible pour un agent. Examinez la modification proposée avant de l'appliquer. |
| Projets (Projects) | `⌘3` | Comparez le contexte de démarrage enregistré par chaque agent aux estimations des instructions, compétences et outils MCP. |
| Sessions | `⌘4` | Saisissez du texte pour filtrer par titre ou projet. Appuyez sur Entrée pour rechercher dans le contenu des échanges. Filtrez sur **Modifications non validées (Edits uncommitted)** pour reprendre un travail inachevé. |
| Exécution en direct (Live Runtime) | `⌘5` | Repérez un agent actif en attente de saisie ou un processus MCP laissé en arrière-plan après la fermeture de son agent. |
| Inventaire (Inventory) | `⌘6` | Remontez d'une compétence, règle, hook, plugin ou serveur MCP jusqu'au fichier qui l'a configuré. |
| Agents | `⌘7` | Comparez les versions installées et les réglages configurés avec les valeurs enregistrées lors des sessions. |

<details>
<summary>Voir Sessions et Diagnostic avec des projets d'exemple</summary>

**Sessions** rassemble les conversations de tous les agents. Les filtres ci-dessous isolent les limites atteintes, les erreurs et les modifications de fichiers en attente.

![Historique des sessions sur six agents, avec filtres pour les erreurs, les limites et les modifications non validées](docs/assets/sessions-dark.png)

**Diagnostic (Doctor)** met en évidence des problèmes de configuration précis. Ici, une commande de serveur manquante et des hooks lents affectent le même projet.

![Vue Diagnostic affichant un avertissement de budget de compétences, une commande MCP manquante et les durées des hooks](docs/assets/doctor-light.png)

</details>

La couverture varie selon l'agent et sa version. Par exemple, l'historique de Cursor sur ordinateur prend en charge la recherche dans les conversations, mais ne fournit ni relevés de quota ni commande de reprise dans Terminal. Git indique l'état actuel d'un fichier, qui peut inclure des changements postérieurs à la session. Les lectures partielles sont signalées, et `≈` identifie les estimations.

## Confidentialité et autorisations

- **Sur votre Mac.** Herdway conserve son index, les notes de travail, la mémoire de projet optionnelle et les sauvegardes d'édition en local. L'application ne comporte aucune télémétrie analytique. Relisez vos notes avant de les partager avec un agent de codage susceptible d'envoyer du contexte à son fournisseur.
- **Modifications de fichiers.** Les éditions de configuration prises en charge affichent un diff, enregistrent une sauvegarde locale et vérifient qu'aucune modification externe n'est survenue entre-temps. Utilisez **⌘Z** pour annuler une édition prise en charge ou **Réglages → Sauvegardes (Settings → Backups)** pour consulter les versions conservées. Les vérifications Git s'effectuent sans fetch des dépôts distants.
- **Vérifications actives.** Les tests MCP peuvent démarrer des processus configurés ou contacter des points de terminaison. Passez en revue les définitions de projets non approuvés avant de les autoriser. Les actualisations d'utilisation d'Antigravity peuvent contacter son fournisseur via `agy`. Examinez les vérifications automatiques dans **Réglages → Général → Analyses (Settings → General → Scans)**.

Consultez [sécurité et accès local](SECURITY.md) pour plus de détails. Utilisez **⇧⌘P** pour activer le Mode confidentialité et vérifiez chaque capture d'écran ou rapport de diagnostic avant de le partager.

## Outils en ligne de commande

Chaque paquet fonctionne également de manière indépendante de l'application et inclut une démonstration hors ligne.

| Projet | À essayer après installation | Bibliothèque Swift |
| --- | --- | --- |
| [MemoPier](https://github.com/Kilbex/MemoPier) | `memopier demo` montre une décision et un relais circulant entre trois agents. | `MemoPierKit` |
| [MCPTare](https://github.com/Kilbex/MCPTare) | `mcptare demo` compare le nombre d'outils, les temps de démarrage et les jetons estimés par schéma. | `MCPTareKit` |
| [QuotaPier](https://github.com/Kilbex/QuotaPier) | `quotapier demo --compact` donne un aperçu d'un affichage de quota sur une ligne pour votre terminal. | `QuotaPierKit` |

## Intégration prévue de Vigla

Une prochaine mise à jour de Herdway intégrera une version améliorée de [Vigla](https://github.com/Kilbex/Vigla). Vigla exécute plusieurs agents de programmation en parallèle, chacun dans son propre arbre de travail Git, et vérifie leurs modifications avant la fusion.

## Localisation

Herdway prend en charge **English (`en`), 简体中文 (`zh-Hans`), 繁體中文 (`zh-Hant`), 日本語 (`ja`), 한국어 (`ko`), Español (`es`), Français (`fr`) et Deutsch (`de`)**. Par défaut, Herdway suit les préférences de langue de macOS (ou `HERDWAY_LANG`). Vous pouvez changer de langue à tout moment dans **Réglages → Général → Espace de travail → Langue (Settings → General → Workspace → Language)**, ce qui synchronise également les libellés affichés de `MCPTareKit`, `QuotaPierKit` et `MemoPierKit`. Les traductions résident dans les catalogues de chaînes Apple standard [Herdway/Resources/Localizable.xcstrings](Herdway/Resources/Localizable.xcstrings) et [Herdway/Resources/InfoPlist.xcstrings](Herdway/Resources/InfoPlist.xcstrings) ; validez-les avec `python3 tools/sync-l10n.py --check`.

## Contribuer

Commencez par le [guide de compilation et de test](CONTRIBUTING.md). Pour une contribution ciblée, reproduisez un enregistrement d'agent manquant ou un cas limite de configuration à l'aide de fichiers synthétiques. Exécutez la suite de tests sur fixtures sans agent actif ni vérification MCP en direct :

```sh
xcodebuild -project Herdway.xcodeproj -scheme Herdway \
  -destination 'platform=macOS' -parallel-testing-enabled NO \
  CODE_SIGN_IDENTITY=- test \
  -skip-testing:HerdwayTests/SmokeTests -skip-testing:HerdwayTests/BenchTests
```

[Journal des modifications](CHANGELOG.md) · [Signaler un problème](https://github.com/Kilbex/Herdway/issues) · [Sécurité](SECURITY.md) · [Licence MIT](LICENSE) · [Mentions tierces](NOTICE)
