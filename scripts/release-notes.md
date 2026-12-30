## English

### Changes in @VERSION@

- **First mount of a large shoot:** the clips are now indexed before the shoot is mounted, with the progress shown in its row. Until now the mount stopped answering during that work, and macOS could show “Server connections interrupted”.
- **Unmounting right after mounting:** the app no longer blocks its own unmount. It lists every mounted clip for the Resolve menu script, which takes minutes on a large shoot; that listing is now stopped first. When macOS still refuses although no program has a file open, the volume is unmounted anyway; it stays mounted while Resolve or another app uses it.
- **Several folders:** Add Folder… (which replaces Choose Folder…, and accepts a multiple selection) keeps a list of folders instead of a single one. Shoots are grouped by folder in the window and the menu, with Mount All; the minus button takes a folder off the list and unmounts its shoots, without touching the files. The current folder is kept, and shoots still mounted from earlier folders are listed again.

- **Shoots of the open Resolve project:** when a project is opened in Resolve, mlv2Resolve mounts the shoots it uses, from the project's link and its media paths, including a shoot moved to another disk under the same name if its folder is listed. If a shoot is missing, it says so and mounts it once its disk or folder is added. Nothing is unmounted automatically. Requires Resolve Studio with external scripting set to Local; can be turned off in Settings.

- **Offline media relinked:** Resolve keeps offline the media it loaded before their shoot was mounted. mlv2Resolve now relinks them in the open project, to the same paths. Media already online are left alone and the project is not saved.

- **Gyro sync on the wrong recording:** when nothing matched around the time of a clip, a weak look-alike from another recording, hours away, could be taken as its sync, mostly after Regenerate in a new session. The camera/A1 clock offset is now taken from the clips shot around it; anywhere else, only a strong match is accepted. Approximate placements use the same local offset and no longer drift by several seconds over a long shoot. Use Regenerate on clips already affected.

- **Moved footage stays linked to its Resolve project:** Resolve only knows the mount path, which does not depend on the disk, so its media come back online once the moved folder is mounted under the same name. The project link used by Open Project now follows too, once the clips confirm it is the same shoot.

- **Thumbnails of anamorphic clips:** 1x3 clips were stretched twice and appeared as an unreadable thin strip, in the list and enlarged. They now have their real proportions. Pointing at a thumbnail shows a magnifier: click to enlarge it, then click the image or press Esc to close.

- **Readable title bar:** content scrolled under the title bar now fades into a blur instead of overlapping the title.

- **Faster thumbnails:** each thumbnail listed every frame of its clip on the mount to find the middle one; the frame count now comes from the MLV header. Thumbnails are also kept on disk (200 MB at most) instead of being developed again after scrolling, a relaunch or a move to another disk, and the visible clips come first.

- **Default lens of moved shoots:** a shoot moved or copied to another folder or disk lost its default lens and sensor position; choosing the lens again regenerated every clip. Both are now found again from the former folder, so synced clips are kept without a new motion analysis.

- **Link an existing Resolve project:** Open Project (and the menu bar) now offers “Link Existing Project…”. It lists the projects of Resolve's current library, folders included, proposes the one named like the mounted footage, links it to the mounted shoots (replacing their previous link) and opens it, offering to add the clips it is missing. Useful when a project was made before, or its link was removed.

- **Moved or copied shoots:** a folder synced by mlv2Resolve, then moved to another folder, disk or Mac, lost its gyro sync history: its .gyroflow files showed as “Existing .gyroflow” (not mlv2Resolve's) and refused clips were analysed again. Synced clips, refusals and per-clip lens and position are now found again from the clip's former location (file name, and the same gyro log for a written .gyroflow), so nothing is recomputed.

- **Thumbnails of 1x3 anamorphic clips:** DNG thumbnails of clips recorded with a non-square pixel aspect (e.g. 1600×2008 shown as 4800×2008) were black with a band of noise. They are now developed with Core Image's RAW filter.

- **DNG sequences on the mount:** MLVFS answered any `.dng` name in a clip folder (e.g. a frame number past the end) with frame 0's attributes, so FFmpeg-based readers probing a numbered sequence never found its end and fell back to a single image. Only listed frames (`<clip>_NNNNNN.dng` below the frame count) exist now. Gyroflow opened from the Resolve plugin (“Open in Gyroflow”) reads the whole clip instead of one frame.

- **Regenerate on refused clips:** Regenerate on a clip whose sync is refused (uncertain match or not enough motion) now rewrites its .gyroflow at the clock position, after backing up the current file, instead of leaving the old file in place.

- **Gyroflow playback of DNG sequences:** Gyroflow’s player only found the first frame of a DNG sequence read directly on the MLVFS mount (shown as 1/1 at 25 fps, no seeking). New .gyroflow projects now point to a folder of symbolic links to the clip’s frames, `.mlv2resolve-gyro/frames/<clip>/` next to the project, through which Gyroflow reads the whole sequence at the clip’s frame rate. The shoot must still be mounted. Existing projects keep their video path; regenerate them to use the link folder.

- **Approximate gyro sync for refused clips:** when a clip has too little usable motion (uncertain match or not enough motion) but other clips of the folder are synced, its .gyroflow is now written at the position given by the camera/A1 clock offset learned on those clips, and the clip shows “Approximate sync (clock)”. The offset is rebuilt from earlier syncs after a remount. Only a log covering the whole clip is used, an existing file is never replaced, and the sync should be refined in Gyroflow.

- **Default slow-motion timeline:** when most clips are high frame rate (48 fps), the proposed timeline rate is the delivery rate they divide into (24 fps; 47.952 → 23.976; 50 → 25) instead of 48 fps, so they play as slow motion. Applies to the Create Project dialog and to Automatic in Settings.

- **CinemaDNG pre tone curve:** new projects disable Camera Raw’s Apply Pre Tone Curve. The DNGs are decoded as P3 D60 / Linear and the input CST expects scene-linear data; the pre tone curve bent that data before the CST, shifting contrast and skin tones (it is what made Apply Inverse OOTF look closer). Existing projects keep their setting.

- **Kubik KINO group output:** the Group Post Clip graph is now a single node carrying the Kubik KINO LUT, from a dedicated model. The disabled Cineon CST inherited from the Kodak model is gone.

- **Kubik KINO color management:** new Settings option next to Kodak 2383. The group output uses KOLOR’s free Kubik KINO LUT (inspired by Kodak 2383 print film), which reads DaVinci Wide Gamut / Intermediate directly and compresses saturated highlights instead of clipping them. Settings links to the download page (https://kolor.company/kubik-luts-for-final-cut-pro-and-davinci-resolve/) and warns when the LUTs are missing; project creation stops before Resolve if they are not installed.

- **Timeline frame rate and slow motion:** the Create Project dialog now offers the timeline frame rate, preselecting the most frequent cadence among the mounted clips (with its clip count) and always offering 23.976, 24 and 25 fps. When 36 or 48 fps clips are detected, an option (on by default, also in Settings) conforms clips at least 1.4× the timeline rate to that rate in Resolve before audio sync and timeline use, so every frame plays as slow motion. Each conformed clip is reported; a refusal keeps the clip at its source rate and is reported too. Near cadences (25 → 24, 30 → 24) stay at real-time speed.

- **Gyroflow on appended clips:** require an available Gyroflow(NiYien) model before importing into All shots. If no model exists, stop before importing any clips. A failed plugin copy or verification is reported as a clip failure rather than a successful import warning.

- **Already-open linked projects:** handle Resolve returning no project when loading an already-active project. After saving successfully, close and retry once in the verified linked folder; failed saves or closes stop the operation. Existing library and folder checks are preserved.

- **Resolve connection:** if default/loopback discovery fails, retry the addresses currently assigned to this Mac. Fixes instances reachable through the Mac's interface address without changing scripting preferences or hard-coding an IP address. Applies to project opening, creation and desqueeze.

- **Project actions:** Open Project is now first and fills the same width as the other buttons. The title field appears in a creation dialog after choosing Create Project, including from the menu bar; cancellation leaves the saved title unchanged and blank titles cannot be submitted.

- **Virtual WAV headers:** correct RIFF and PCM chunk lengths, which previously announced eight bytes beyond the virtual file boundaries and produced Resolve audio-size warnings. PCM samples are unchanged. This fixes the confirmed header defect; Resolve crashes, scripting connection failures and first-pass playback latency remain under investigation.

- **Playback cache:** replace the four-frame limit with a 256 MiB idle-frame budget and least-recently-used eviction. Resolve’s read-ahead window can be reused without retaining every open DNG frame indefinitely.

- **Detailed preparation progress:** mounted DNG discovery now reports each clip and a counter, followed by script preparation, Resolve connection and project opening. Progress no longer moves backwards between phases. Linked projects scan only their associated mounted folders.

- **Bounded decoded-frame cache:** keeping DNG files open in Resolve no longer retains every decoded frame in memory. Idle pixel buffers are evicted while active reads remain protected; re-decoding preserves the handle’s Dual ISO mode.

- **Existing project updates:** new clips can optionally be appended to All shots and assigned to the All color group. Detailed progress is restored when opening and updating a linked project.
- **Moved footage:** verified per-clip gyro excerpts are reconnected automatically on mount after a folder move, including when the local ownership history is missing. Original sidecars are backed up; synchronization and stabilization settings are preserved.

- **New clips in existing Resolve projects:** opening a linked project now offers to import missing clips and apply desqueeze and audio sync. Declining opens the project without adding clips; existing media, timelines and settings are preserved.

- **Kodak Group Post Clip:** the preset now contains only the DWG/Intermediate → Rec.709/Cineon CST and Kodak 2383 D60 LUT. The final Rec.709-A conversion node is removed. Forward and Inverse OOTF are disabled; White Point Adaptation remains enabled. Applies to newly created projects.

- **Faster Gyro sync remounts:** unchanged no-log, insufficient-motion and ambiguous results are remembered across restarts. New clips are processed normally; changes to source files, gyro logs or settings invalidate the cached result. Regenerate always forces a new attempt. Existing synchronized clips no longer appear to undergo motion analysis during validation.

- **Large Resolve projects:** preparation now continues while progress is reported, saves every 25 clips, and isolates individual clip failures. A live task label, clip counter and percentage accompany the spinner. Five minutes without progress produces an explicit timeout message.

- **Group color pipeline:** all timeline clips share the All group, with input CST in Group Pre Clip and Rec709-A or two-node Kodak output in Group Post Clip. The Timeline graph stays empty. This applies to new projects; existing grades are preserved.

- **Dual ISO preview memory fix:** Smooth Editing now releases its temporary histograms when Dual ISO detection fails, preventing memory accumulation during repeated frame reads.
- **Gyroflow playback:** each clip now uses a lossless SenseFlow log excerpt with ten-second handles instead of loading the full session log in every node.
- **Existing shoots:** app-generated Gyroflow files are optimized automatically on remount, with backups; foreign projects and original logs are preserved. Keep the hidden `.mlv2resolve-gyro` folder with the footage. Restart Resolve after migration to release old gyro caches.

**Requirements:** Apple Silicon Mac, macOS 14 or later; Resolve 21.1.1 tested for the timeline model. Resolve Studio supports direct scripting; Resolve Free uses Workspace → Scripts → mlv2Resolve after choosing the action in the app. FUSE-T is offered on first launch if missing.

**Install:** unzip, move `mlv2Resolve.app` to `/Applications`, open it. The app is not notarized: for the first launch use **System Settings → Privacy & Security → Open Anyway**.

Verify: `shasum -a 256 -c mlv2Resolve-@VERSION@-macos-arm64.zip.sha256`

Source (GPL-3.0-or-later): https://github.com/@REPO@/tree/@TAG@

## Français

### Nouveautés de @VERSION@

- **Premier montage d’un gros tournage :** les plans sont désormais indexés avant le montage, avec la progression affichée sur la ligne du tournage. Jusqu’ici, le montage ne répondait plus pendant ce travail et macOS pouvait afficher « Connexions au serveur interrompues ».
- **Démontage juste après un montage :** l’app ne bloque plus son propre démontage. Elle liste tous les plans montés pour le script du menu Resolve, ce qui dure plusieurs minutes sur un gros tournage ; cette lecture est désormais arrêtée d’abord. Si macOS refuse encore alors qu’aucun programme n’a de fichier ouvert, le volume est quand même démonté ; il reste monté tant que Resolve ou une autre app l’utilise.
- **Plusieurs dossiers :** Ajouter un dossier… (qui remplace Choisir un dossier… et accepte une sélection multiple) conserve une liste de dossiers au lieu d’un seul. Les tournages sont regroupés par dossier dans la fenêtre et le menu, avec Tout monter ; le bouton moins retire un dossier de la liste et démonte ses tournages, sans toucher aux fichiers. Le dossier actuel est conservé, et les tournages encore montés depuis d’anciens dossiers sont de nouveau listés.

- **Tournages du projet Resolve ouvert :** à l’ouverture d’un projet dans Resolve, mlv2Resolve monte les tournages qu’il utilise, d’après le lien du projet et les chemins de ses médias, y compris un tournage déplacé sur un autre disque sous le même nom si son dossier est dans la liste. S’il manque un tournage, l’app l’indique et le monte dès que son disque ou son dossier est ajouté. Rien n’est démonté automatiquement. Nécessite Resolve Studio avec les scripts externes réglés sur Local ; désactivable dans les réglages.

- **Médias hors ligne reconnectés :** Resolve garde hors ligne les médias chargés avant le montage de leur tournage. mlv2Resolve les reconnecte maintenant dans le projet ouvert, vers les mêmes chemins. Les médias déjà en ligne ne sont pas touchés et le projet n’est pas enregistré.

- **Synchro gyro sur le mauvais enregistrement :** quand rien ne correspondait autour de l’heure d’un clip, une faible ressemblance dans un autre enregistrement, à des heures d’écart, pouvait être retenue, surtout après Regenerate dans une nouvelle session. L’écart d’horloge caméra/A1 vient maintenant des clips tournés autour ; ailleurs, seule une correspondance forte est acceptée. Les placements approximatifs utilisent ce même écart local et ne dérivent plus de plusieurs secondes sur un long tournage. Utilisez Regenerate sur les clips déjà touchés.

- **Les rushs déplacés restent liés à leur projet Resolve :** Resolve ne connaît que le chemin de montage, qui ne dépend pas du disque ; ses médias redeviennent donc disponibles dès que le dossier déplacé est monté sous le même nom. Le lien utilisé par Ouvrir le projet suit maintenant aussi, une fois que les clips confirment qu’il s’agit du même tournage.

- **Vignettes des clips anamorphiques :** les clips 1x3 étaient étirés deux fois et apparaissaient comme une fine bande illisible, dans la liste comme en grand. Ils ont maintenant leurs vraies proportions. Au survol, une loupe apparaît : cliquez pour agrandir la vignette, puis cliquez sur l’image ou appuyez sur Échap pour fermer.

- **Barre de titre lisible :** le contenu qui défile sous la barre de titre se fond maintenant dans un flou au lieu de se superposer au titre.

- **Vignettes plus rapides :** chaque vignette listait toutes les images de son clip sur le montage pour trouver celle du milieu ; le nombre d’images vient maintenant de l’en-tête MLV. Les vignettes sont aussi conservées sur disque (200 Mo au plus) au lieu d’être développées à nouveau après un défilement, un relancement ou un changement de disque, et les clips visibles passent en premier.

- **Objectif par défaut des dossiers déplacés :** un dossier déplacé ou copié vers un autre dossier ou disque perdait son objectif et sa position de capteur par défaut ; choisir à nouveau l’objectif régénérait tous les clips. Les deux sont maintenant retrouvés depuis l’ancien dossier : les clips synchronisés sont conservés sans nouvelle analyse de mouvement.

- **Lier un projet Resolve existant :** Ouvrir projet (et la barre des menus) propose « Lier un projet existant… ». La liste des projets de la bibliothèque Resolve courante, dossiers compris, s'affiche avec en premier celui qui porte le nom des rushes montés ; le projet choisi est lié aux tournages montés (à la place de leur lien précédent) puis ouvert, avec la proposition d'y ajouter les plans manquants. Utile pour un projet créé auparavant ou dont le lien a été supprimé.

- **Dossiers déplacés ou copiés :** un dossier synchronisé par mlv2Resolve puis déplacé (autre dossier, disque ou Mac) perdait son historique de synchro gyro : ses .gyroflow apparaissaient comme « .gyroflow existant » (non écrit par mlv2Resolve) et les clips refusés étaient réanalysés. Les clips synchronisés, les refus et l’objectif et la position propres à chaque clip sont maintenant retrouvés depuis l’ancien emplacement du clip (même nom de fichier, et même log gyro pour un .gyroflow écrit) : rien n’est recalculé.

- **Vignettes des clips anamorphiques 1x3 :** les vignettes DNG des clips à pixels non carrés (p. ex. 1600×2008 affichés en 4800×2008) étaient noires avec une bande de bruit. Elles sont maintenant développées avec le filtre RAW de Core Image.

- **Séquences DNG sur le montage :** MLVFS répondait à n’importe quel nom `.dng` d’un dossier de plan (par exemple un numéro d’image au-delà de la fin) avec les attributs de l’image 0 ; les lecteurs basés sur FFmpeg qui sondent une séquence numérotée n’en trouvaient jamais la fin et se rabattaient sur une seule image. Seules les images listées (`<plan>_NNNNNN.dng` sous le nombre d’images) existent désormais. Gyroflow ouvert depuis le plugin Resolve (« Open in Gyroflow ») lit tout le plan au lieu d’une image.

- **Régénérer un plan refusé :** « Regenerate » sur un plan dont la synchro est refusée (correspondance incertaine ou mouvement insuffisant) réécrit désormais son .gyroflow à la position donnée par l’horloge, après sauvegarde du fichier actuel, au lieu de laisser l’ancien fichier en place.

- **Lecture des séquences DNG dans Gyroflow :** le lecteur de Gyroflow ne trouvait que la première image d’une séquence DNG lue directement sur le montage MLVFS (affichée 1/1 à 25 fps, tête de lecture bloquée). Les nouveaux projets .gyroflow pointent désormais vers un dossier de liens symboliques vers les images du plan, `.mlv2resolve-gyro/frames/<plan>/` à côté du projet, par lequel Gyroflow lit toute la séquence à la cadence du plan. Le tournage doit rester monté. Les projets existants gardent leur chemin vidéo ; régénérez-les pour utiliser le dossier de liens.

- **Synchro gyro approximative pour les plans refusés :** quand un plan a trop peu de mouvement exploitable (correspondance incertaine ou mouvement insuffisant) mais que d’autres plans du dossier sont synchronisés, son .gyroflow est désormais écrit à la position donnée par le décalage d’horloge boîtier/A1 appris sur ces plans, avec l’état « Synchro approximative (horloge) ». Le décalage est reconstruit à partir des synchros précédentes après un remontage. Seul un journal couvrant tout le plan est utilisé, aucun fichier existant n’est remplacé, et la synchro est à affiner dans Gyroflow.

- **Timeline au ralenti par défaut :** si la majorité des plans est à haute cadence (48 fps), la cadence proposée est la cadence de diffusion correspondante (24 fps ; 47,952 → 23,976 ; 50 → 25) au lieu de 48 fps, pour une lecture au ralenti. S’applique à la modale Créer projet et au mode Automatique des Réglages.

- **Courbe de pré-tonalité CinemaDNG :** les nouveaux projets désactivent Apply Pre Tone Curve dans Camera Raw. Les DNG sont décodés en P3 D60 / Linear et le CST d’entrée attend une image linéaire scène ; la courbe déformait cette image avant le CST, modifiant contraste et carnations (c’est ce qui rendait Apply Inverse OOTF plus juste). Les projets existants gardent leur réglage.

- **Sortie de groupe Kubik KINO :** le graphe Group Post Clip n’a plus qu’un seul nœud portant la LUT Kubik KINO, issu d’un modèle dédié. Le CST Cineon désactivé hérité du modèle Kodak disparaît.

- **Gestion des couleurs Kubik KINO :** nouvelle option des Réglages à côté de Kodak 2383. La sortie du groupe utilise la LUT gratuite Kubik KINO de KOLOR (inspirée du film de tirage Kodak 2383), qui lit directement DaVinci Wide Gamut / Intermediate et compresse les hautes lumières saturées au lieu de les écrêter. Les Réglages renvoient vers la page de téléchargement (https://kolor.company/kubik-luts-for-final-cut-pro-and-davinci-resolve/) et signalent l’absence des LUT ; la création de projet s’arrête avant Resolve si elles ne sont pas installées.

- **Cadence de timeline et ralenti :** la modale Créer projet propose la cadence de la timeline, présélectionne la cadence la plus fréquente parmi les plans montés (avec leur nombre) et propose toujours 23,976, 24 et 25 fps. Si des plans à 36 ou 48 fps sont détectés, une option (activée par défaut, également dans les Réglages) conforme dans Resolve les plans d’au moins 1,4× la cadence de la timeline, avant la synchro audio et l’ajout à la timeline : chaque image est lue au ralenti. Chaque plan conformé est signalé ; un refus conserve la cadence source et est signalé aussi. Les cadences proches (25 → 24, 30 → 24) restent en vitesse réelle.

- **Gyroflow sur les plans ajoutés :** présence d’un modèle Gyroflow(NiYien) exigée avant l’import dans All shots. Sans modèle disponible, arrêt avant tout import de plans. Un échec de copie ou de vérification du plugin est signalé comme un échec du plan, au lieu d’un simple avertissement d’import réussi.

- **Projet lié déjà ouvert :** prise en charge d’une réponse vide de Resolve lorsque le projet demandé est déjà actif. Après sauvegarde réussie, fermeture puis réouverture dans le dossier vérifié du lien ; un échec de sauvegarde ou de fermeture arrête l’opération. Les contrôles de bibliothèque et de dossier sont conservés.

- **Connexion à Resolve :** si la découverte par défaut/loopback échoue, réessai via les adresses actuellement attribuées à ce Mac. Corrige les instances accessibles via l’adresse locale du Mac, sans modifier les préférences de scripts ni coder une adresse IP fixe. S’applique à l’ouverture, la création et au désanamorphosage.

- **Actions des projets :** Ouvrir projet passe en première position et occupe la même largeur que les autres boutons. Le titre est demandé dans une modale après le choix de Créer projet, y compris depuis la barre des menus ; annuler conserve le titre mémorisé et un titre vide ne peut pas être validé.

- **En-têtes WAV virtuels :** correction des tailles RIFF et PCM, qui annonçaient huit octets au-delà des limites du fichier virtuel et provoquaient des avertissements audio dans Resolve. Les échantillons PCM sont inchangés. Cette correction traite le défaut d’en-tête confirmé ; les plantages de Resolve, l’échec de connexion aux scripts et les ralentissements à la première lecture restent en cours d’investigation.

- **Cache de lecture :** la limite de quatre images est remplacée par un budget de 256 Mio pour les images inactives, avec éviction des moins récemment lues. Les lectures anticipées de Resolve sont réutilisées sans retenir indéfiniment toutes les images des DNG ouverts.

- **Progression détaillée :** l’analyse des DNG montés affiche chaque plan et un compteur, puis distingue la préparation des scripts, la connexion et l’ouverture dans Resolve. La progression ne recule plus entre les étapes. Seuls les dossiers associés au projet lié sont analysés.

- **Cache des images décodées borné :** les fichiers DNG conservés ouverts par Resolve ne retiennent plus toutes leurs images en mémoire. Les images inactives sont libérées sans interrompre les lectures ; leur redécodage conserve le mode Dual ISO du fichier ouvert.

- **Mise à jour des projets existants :** les nouveaux plans peuvent être ajoutés à All shots et affectés au groupe couleur All. La progression détaillée est rétablie à l’ouverture et pendant la mise à jour d’un projet lié.
- **Rushs déplacés :** les extraits gyro vérifiés sont reconnectés automatiquement au montage après déplacement du dossier, même sans historique local de propriété. Les fichiers originaux sont sauvegardés ; les réglages de synchronisation et de stabilisation sont conservés.

- **Nouveaux plans dans les projets Resolve existants :** à l’ouverture d’un projet lié, une modale propose d’importer les plans manquants avec désanamorphosage et synchronisation audio. En cas de refus, le projet s’ouvre sans ajout ; les médias existants, timelines et réglages sont conservés.

- **Group Post Clip Kodak :** le preset conserve uniquement le CST DWG/Intermediate → Rec.709/Cineon et la LUT Kodak 2383 D60. Le dernier nœud de conversion Rec.709-A est supprimé. Forward et Inverse OOTF sont désactivés ; White Point Adaptation reste activée. Ce changement concerne les nouveaux projets.

- **Remontage Gyro sync accéléré :** les résultats sans journal, sans mouvement suffisant ou ambigus sont mémorisés entre les redémarrages. Les nouveaux plans sont traités normalement ; toute modification des fichiers sources, des journaux gyro ou des réglages invalide le résultat mémorisé. Regenerate force toujours un nouvel essai. Les plans synchronisés ne sont plus affichés comme en cours d’analyse pendant leur vérification.

- **Gros projets Resolve :** la préparation continue tant qu’elle progresse, sauvegarde tous les 25 plans et isole les erreurs individuelles. La roue est accompagnée de la tâche en cours, du compteur de plans et d’un pourcentage. Cinq minutes sans progression déclenchent un message explicite.

- **Couleurs par groupe :** tous les plans de la timeline rejoignent All, avec CST d’entrée en Group Pre Clip et sortie Rec709-A ou Kodak à deux nœuds en Group Post Clip. Le graphe Timeline reste vide. Ce changement concerne les nouveaux projets ; les étalonnages existants sont conservés.

- **Correction mémoire de la prévisualisation Dual ISO :** Smooth Editing libère désormais ses histogrammes temporaires lorsque la détection Dual ISO échoue, évitant une accumulation mémoire lors des lectures répétées.
- **Lecture Gyroflow :** chaque plan utilise un extrait SenseFlow sans perte, avec dix secondes de marge, au lieu de charger le journal de toute la séance dans chaque nœud.
- **Tournages existants :** les fichiers Gyroflow générés par l’app sont optimisés automatiquement au remontage, avec sauvegarde ; les fichiers externes et les journaux originaux sont conservés. Gardez le dossier caché `.mlv2resolve-gyro` avec les rushs. Redémarrez Resolve après migration pour libérer ses anciens caches gyro.

**Prérequis :** Mac Apple Silicon, macOS 14 ou ultérieur ; modèle de timeline testé avec Resolve 21.1.1. Scripting direct avec Resolve Studio ; avec Resolve gratuit, lancez Workspace → Scripts → mlv2Resolve après avoir choisi l’action dans l’app. FUSE-T est proposé au premier lancement s’il manque.

**Installation :** décompressez, placez `mlv2Resolve.app` dans `/Applications`, ouvrez-la. L’app n’est pas notarisée : au premier lancement, utilisez **Réglages Système → Confidentialité et sécurité → Ouvrir quand même**.

Vérification : `shasum -a 256 -c mlv2Resolve-@VERSION@-macos-arm64.zip.sha256`

Code source (GPL-3.0-or-later) : https://github.com/@REPO@/tree/@TAG@
