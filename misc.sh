alias pps='podman ps -a --format "table {{.Names}}\t{{.Status}}\t{{.CreatedHuman}}\t{{.Image}}\t{{.Ports}}"'
source ~/.bashrc

hostname -I

cat ~/AppData/caddy/Caddyfile

ssh sntfm@piska.tail3cf5b4.ts.net