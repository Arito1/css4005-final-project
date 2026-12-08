#!/bin/bash
# Fill the catalogue with example exhibitions. scripts/seed.sh [URL], default: the cloud platform
. "$(dirname "$0")/lib.sh"
URL=${1:-$(app_url)}
while IFS='|' read -r title description; do
  curl -skf -X POST "$URL/api/items" -H 'content-type: application/json' -d "{\"title\":\"$title\",\"description\":\"$description\"}"
  echo
done << 'EOF'
Colours of the Steppe|Kazakh landscape painting of the 20th century. Hall 1
Silk Road Textiles|Carpets, felt and embroidery from Central Asia. Hall 2
Light and Concrete|Photographs of modernist Almaty. Hall 3
New Media Lab|Interactive works by young digital artists. Hall 4
Bronze and Gold|Saka jewellery and its modern interpretations. Hall 5
EOF
