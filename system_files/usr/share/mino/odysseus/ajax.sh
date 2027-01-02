#!/bin/sh
# Runs inside the odysseus-ajax container: fetches Ajax once into the volume, then serves it on the GPU.
# Revision and checksums are pinned: bump them together to move to a newer Ajax.
set -eu
cd /models
url=https://huggingface.co/pewdsiepie/Ajax-9B-GGUF/resolve/9b5d7f1e836ebf8c3d1061264aedfb482ced73ed
while read -r sum file; do
    [ -e "$file" ] && continue
    curl -fL --no-progress-meter --retry 5 -C - -o "$file.part" "$url/$file"
    echo "$sum  $file.part" | sha256sum -c || { rm "$file.part"; exit 1; }
    mv "$file.part" "$file"
done <<'FILES'
0484bdb9ce47c5ffc3f2bdee86c1a7a6a91ae3b31a1563baf73d707160b63723 ajax-base-Q4_K_M.gguf
9829109f27c7cd01a9ab11e3e9a1a4d8ed1b000d776d373aad05aec43428184f ajax-adapter-f32.gguf
c8cdf77cfff9640da21570a7cd9a520eba6385d38f4fd825a3b1a9c6dde16ec9 mmproj-ajax-f16.gguf
FILES
# Flags from the model card. The alias is how Odysseus recognizes Ajax. The model leaves memory after
# 10 idle minutes and comes back with the next message.
cd /app  # it looks for its libraries in the current directory
exec ./llama-server --host 127.0.0.1 --port 8080 --alias Ajax \
    -m /models/ajax-base-Q4_K_M.gguf --lora /models/ajax-adapter-f32.gguf --mmproj /models/mmproj-ajax-f16.gguf --image-max-tokens 1024 \
    --jinja -ngl 99 -c 65536 --temp 1.0 --top-p 0.95 --spec-type draft-mtp --spec-draft-n-max 3 \
    --sleep-idle-seconds 600
