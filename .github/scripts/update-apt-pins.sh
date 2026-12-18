#!/usr/bin/env bash
# Bumps every `package=version` pin in the Dockerfile to the candidate version
# that apt would install in the Dockerfile's base image today.
# Writes a Markdown list of the changes to $1 (default: apt-pin-changes.md).
set -euo pipefail

cd "$(dirname "$0")/../.."
changes_file=${1:-apt-pin-changes.md}

base_image=$(awk '/^FROM/ { print $2; exit }' Dockerfile)
# Pins are lower-case Debian package names followed by a version starting with a digit;
# this keeps ENV assignments and `DPkg::Options::=` out.
mapfile -t pins < <(grep -oE '\b[a-z0-9][a-z0-9+.-]*=[0-9][^[:space:]]*' Dockerfile)
if [ "${#pins[@]}" -eq 0 ]; then
  echo "No apt pins found in Dockerfile" >&2
  exit 1
fi
packages=$(printf '%s\n' "${pins[@]}" | cut -d= -f1 | tr '\n' ' ')

out_dir=$(mktemp -d)
trap 'rm -rf "$out_dir"' EXIT

# Built through buildx rather than `docker run` so the lookup pulls the base image
# with the same registry configuration as the image build.
docker buildx build --no-cache --quiet --output "type=local,dest=$out_dir" -f - . >/dev/null <<EOF
FROM $base_image AS lookup
USER root
RUN apt-get update -qq && \
    for p in $packages; do \
      printf '%s=%s\n' "\$p" "\$(apt-cache policy "\$p" | awk '/Candidate:/ { print \$2 }')"; \
    done > /candidates
FROM scratch
COPY --from=lookup /candidates /
EOF

: > "$changes_file"
for pin in "${pins[@]}"; do
  package=${pin%%=*}
  current=${pin#*=}
  candidate=$(awk -F= -v p="$package" '$1 == p { print substr($0, length(p) + 2) }' "$out_dir/candidates")
  if [ -z "$candidate" ] || [ "$candidate" = "(none)" ]; then
    echo "::warning::No candidate version found for $package" >&2
    continue
  fi
  if [ "$candidate" != "$current" ]; then
    PIN_OLD="$pin" PIN_NEW="$package=$candidate" perl -pi -e 's/\Q$ENV{PIN_OLD}\E(?=\s)/$ENV{PIN_NEW}/' Dockerfile
    echo "- \`$package\`: \`$current\` → \`$candidate\`" >> "$changes_file"
  fi
done

cat "$changes_file"
