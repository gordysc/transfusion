#!/bin/sh
set -eu
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
printf '#!/bin/sh\necho transfusion\n' > "$d/prompt"
chmod +x "$d/prompt"
export TRANSFUSION_TEST_PROMPT="$d/prompt"
case $(uname -s) in
    Linux) export TRANSFUSION_DOCKER_BINARY="$PWD/transfusion" ;;
    *) export TRANSFUSION_DOCKER_BINARY="$PWD/Transfusion.app/Contents/MacOS/transfusion" ;;
esac
BLOOD_NO_VERDICT_CACHE=1 blood test -k 'Docker connection' --show-output
