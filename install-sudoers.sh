#!/bin/zsh
# Installe la règle qui laisse Backpack couper et rétablir la veille, et changer le mode
# d'énergie du profil batterie, sans mot de passe. Elle n'autorise que ces commandes exactes,
# rien d'autre de pmset ni de root.
set -e
USER_NAME="$(id -un)"
RULE="$(mktemp)"
cat > "$RULE" <<EOF
# Backpack : couper et rétablir la mise en veille, changer le mode d'énergie sur batterie.
$USER_NAME ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1, /usr/bin/pmset -b powermode 0, /usr/bin/pmset -b powermode 1, /usr/bin/pmset -b powermode 2
EOF

/usr/sbin/visudo -cf "$RULE"
sudo install -m 0440 -o root -g wheel "$RULE" /etc/sudoers.d/backpack
# L'app s'appelait Veilleur : son ancienne règle part avec le renommage.
sudo rm -f /etc/sudoers.d/veilleur
rm -f "$RULE"
sudo -k
sudo -n -l /usr/bin/pmset -a disablesleep 0 >/dev/null && echo "Règle installée : Backpack peut couper la veille."
