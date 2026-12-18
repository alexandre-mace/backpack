#!/bin/zsh
# Installe la règle qui laisse Veilleur couper et rétablir la veille sans mot de passe.
# Elle n'autorise que ces deux commandes exactes, rien d'autre de pmset ni de root.
set -e
USER_NAME="$(id -un)"
RULE="$(mktemp)"
cat > "$RULE" <<EOF
# Veilleur : couper et rétablir la mise en veille, et rien d'autre.
$USER_NAME ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1
EOF

/usr/sbin/visudo -cf "$RULE"
sudo install -m 0440 -o root -g wheel "$RULE" /etc/sudoers.d/veilleur
rm -f "$RULE"
sudo -k
sudo -n -l /usr/bin/pmset -a disablesleep 0 >/dev/null && echo "Règle installée : Veilleur peut couper la veille."
