#!/usr/bin/bash
# Menu entry of Odysseus: start the pod, wait for the web app, open it.
set -uo pipefail
url=http://localhost:7011
if ! curl -fs -o /dev/null "$url/api/health"; then
    notify-send -a Odysseus "Odysseus si sta avviando" "La prima volta scarica circa 2 GB, più 7 GB per il modello Ajax."
    systemctl --user start odysseus-pod.service odysseus.service &&
        timeout 180 bash -c "until curl -fs -o /dev/null $url/api/health; do sleep 1; done" ||
        { notify-send -a Odysseus -u critical "Odysseus non parte" "journalctl --user -u odysseus"; exit 1; }
    # Each update leaves the previous image behind without a name: drop ours only.
    podman images --filter dangling=true --format '{{.ID}} {{.History}}' |
        awk '/odysseus-dev\/odysseus|ggml-org\/llama\.cpp/ {print $1}' | xargs -r podman rmi >/dev/null
fi
xdg-open "$url"
