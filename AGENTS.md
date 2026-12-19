# Backpack

App de barre des menus qui garde le MacBook éveillé capot fermé, en remplacement d'Amphetamine.
Elle s'appelait Veilleur jusqu'au renommage en Backpack.
L'usage : laisser tourner des agents IA avec le Mac fermé dans un sac à dos, d'où les
garde-fous de chaleur et de batterie.
Un seul fichier Swift (`Sources/main.swift`), sans projet Xcode.

- **Le levier** : `pmset -a disablesleep 1`. `caffeinate` et les assertions IOKit n'empêchent
  pas la veille capot fermé sur batterie : le journal `pmset -g log` l'a montré avec Amphetamine.
  La commande demande root, d'où la règle `/etc/sudoers.d/backpack` que pose
  `install-sudoers.sh`, limitée aux commandes exactes que l'app lance via `sudo -n`.
- **Le mode économie d'énergie** : pendant une session, le profil batterie passe en
  `pmset -b powermode 1` (plafond vers 13 W sur M5 Max, contre 40 à 65 W sous charge). Le mode
  d'avant est gardé dans les préférences (`savedBatteryPowerMode`) et remis dès que la veille
  revient, y compris au lancement après un plantage.
- **L'état réel** se lit dans `pmset -g` (`SleepDisabled 1`), jamais dans une variable seule.
- **Le mode sac à dos** est un interrupteur, sans durée.
- **L'écran capot fermé** ne s'éteint pas forcément tout seul quand la veille est coupée : Backpack
  l'éteint (`pmset displaysleepnow`) à la fermeture du capot, notifiée par IOKit, et à chaque contrôle.
  À la fermeture, il verrouille aussi la session (`SACLockScreenImmediate`, privée, de login.framework).
- **Les garde-fous** : batterie sous 20 %, Mac qui chauffe, fermeture de l'app. Ils ne sont pas
  affichés dans le menu : ce sont des réglages par défaut.
  Au lancement, l'app rétablit toujours la veille : une veille coupée qu'elle trouve en
  démarrant vient d'un plantage ou d'un redémarrage.
- **L'icône** est dessinée à chaque construction par `Tools/make-icon.swift`, à partir du
  symbole `backpack.fill` : pas d'image binaire dans le dépôt. Celle de la barre des menus
  est dessinée dans le code (`MenuBarIcon`) : le symbole y passait pour une batterie. Active,
  elle reprend l'icône de l'app : sac bleu dans une pastille claire.
- **Construire** : `./build-app.sh` (dans `build/`) ou `./build-app.sh --install`
  (copie dans `/Applications` et relance).
