#!/bin/sh
# Fail when a scan's image-ref is not an image deployed by the compose file.
# Some apps list a sidecar first (electrs-liquid), and some scan more than one
# image (nutshell + lnd bakery), so compare every image-ref against every image.
set -eu
scan="$1"
compose="$2"
scanned_list=$(grep -E "^[[:space:]]+image-ref: '" "$scan" | sed -E "s/^[[:space:]]+image-ref: '([^']+)'.*/\1/")
echo "compose images:"
grep -E '^[[:space:]]+image:' "$compose" | awk '{print $2}' | tr -d '"'
echo "scan targets:"
printf '%s\n' "$scanned_list"
[ -n "$scanned_list" ] || { echo "FAIL: no image-ref in $scan"; exit 1; }
count=0
while IFS= read -r scanned; do
  [ -n "$scanned" ] || continue
  found=0
  for image in $(grep -E '^[[:space:]]+image:' "$compose" | awk '{print $2}' | tr -d '"'); do
    if [ "$image" = "$scanned" ]; then found=1; break; fi
  done
  [ "$found" -eq 1 ] || { echo "FAIL: scan target $scanned is not deployed by $compose"; exit 1; }
  count=$((count + 1))
done <<EOF
$scanned_list
EOF
[ "$count" -gt 0 ] || { echo "FAIL: no usable image-ref in $scan"; exit 1; }
echo "✓ all $count scan target(s) match compose images"
