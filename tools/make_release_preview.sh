#!/bin/zsh
# Write an SVG social/release preview for a Henge Remastered tag.
# Usage: tools/make_release_preview.sh 0.3.0-beta.2 [out.svg]
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TAG="${1:?tag required, e.g. 0.3.0-beta.2}"
OUT="${2:-$ROOT/docs/previews/${TAG}.svg}"
mkdir -p "$(dirname "$OUT")"

# Escape XML text.
esc() { print -r -- "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g'; }

LABEL="BETA"
case "$TAG" in
  *-beta*|*-rc*|*-alpha*) LABEL="BETA" ;;
  *) LABEL="RELEASE" ;;
esac

TITLE="$(esc "Henge Remastered")"
SUB="$(esc "Real macOS. On your iPhone.")"
VER="$(esc "$TAG")"
BADGE="$(esc "$LABEL")"

cat > "$OUT" <<EOF
<svg xmlns="http://www.w3.org/2000/svg" width="1280" height="640" viewBox="0 0 1280 640" role="img" aria-label="${TITLE} ${VER}">
  <defs>
    <linearGradient id="bg" x1="0" y1="0" x2="1" y2="1">
      <stop offset="0%" stop-color="#0B0F1A"/>
      <stop offset="55%" stop-color="#121826"/>
      <stop offset="100%" stop-color="#0A162F"/>
    </linearGradient>
    <linearGradient id="glow" x1="0.2" y1="0" x2="0.9" y2="1">
      <stop offset="0%" stop-color="#2E6BFF" stop-opacity="0.45"/>
      <stop offset="100%" stop-color="#2E6BFF" stop-opacity="0"/>
    </linearGradient>
    <linearGradient id="phone" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0%" stop-color="#1C2438"/>
      <stop offset="100%" stop-color="#0E1422"/>
    </linearGradient>
    <linearGradient id="desk" x1="0" y1="0" x2="1" y2="1">
      <stop offset="0%" stop-color="#2A3348"/>
      <stop offset="100%" stop-color="#151B2A"/>
    </linearGradient>
    <filter id="soft" x="-20%" y="-20%" width="140%" height="140%">
      <feGaussianBlur stdDeviation="28"/>
    </filter>
  </defs>

  <rect width="1280" height="640" fill="url(#bg)"/>
  <circle cx="980" cy="120" r="260" fill="url(#glow)" filter="url(#soft)"/>
  <circle cx="180" cy="560" r="200" fill="#2E6BFF" opacity="0.12" filter="url(#soft)"/>

  <!-- faint grid -->
  <g stroke="#FFFFFF" stroke-opacity="0.04" stroke-width="1">
    <path d="M0 80 H1280 M0 160 H1280 M0 240 H1280 M0 320 H1280 M0 400 H1280 M0 480 H1280 M0 560 H1280"/>
    <path d="M160 0 V640 M320 0 V640 M480 0 V640 M640 0 V640 M800 0 V640 M960 0 V640 M1120 0 V640"/>
  </g>

  <!-- copy -->
  <g font-family="ui-sans-serif, system-ui, -apple-system, Segoe UI, Helvetica, Arial, sans-serif" fill="#F4F7FF">
    <rect x="72" y="86" rx="10" ry="10" width="92" height="34" fill="#2E6BFF"/>
    <text x="118" y="109" text-anchor="middle" font-size="15" font-weight="700" letter-spacing="1.5">${BADGE}</text>

    <text x="72" y="190" font-size="64" font-weight="750">${TITLE}</text>
    <text x="72" y="248" font-size="28" fill="#A9B6D3">${SUB}</text>
    <text x="72" y="310" font-size="22" fill="#7E8BA8">Own JIT · Metal GPU · on-device install</text>

    <rect x="72" y="360" rx="14" ry="14" width="420" height="56" fill="#111827" stroke="#2E6BFF" stroke-opacity="0.55" stroke-width="2"/>
    <text x="96" y="395" font-size="24" font-weight="650" fill="#E8EEFF">${VER}</text>
  </g>

  <!-- phone + desk preview -->
  <g transform="translate(760 90)">
    <rect x="0" y="0" width="380" height="460" rx="42" fill="url(#phone)" stroke="#3A4663" stroke-width="3"/>
    <rect x="150" y="18" width="80" height="10" rx="5" fill="#2A3348"/>
    <rect x="22" y="44" width="336" height="392" rx="24" fill="#070B14"/>

    <!-- desk chrome -->
    <rect x="40" y="64" width="300" height="48" rx="14" fill="url(#desk)"/>
    <circle cx="68" cy="88" r="10" fill="#2E6BFF"/>
    <rect x="88" y="80" width="120" height="8" rx="4" fill="#6B7A99"/>
    <rect x="88" y="96" width="72" height="6" rx="3" fill="#3E4A66"/>

    <!-- mac window -->
    <rect x="48" y="128" width="284" height="168" rx="16" fill="#101826" stroke="#2E6BFF" stroke-opacity="0.35"/>
    <rect x="48" y="128" width="284" height="28" rx="16" fill="#182033"/>
    <circle cx="68" cy="142" r="5" fill="#FF5F57"/>
    <circle cx="86" cy="142" r="5" fill="#FEBC2E"/>
    <circle cx="104" cy="142" r="5" fill="#28C840"/>
    <rect x="64" y="172" width="160" height="10" rx="5" fill="#2E6BFF" opacity="0.85"/>
    <rect x="64" y="192" width="220" height="8" rx="4" fill="#3A4663"/>
    <rect x="64" y="210" width="190" height="8" rx="4" fill="#3A4663"/>
    <rect x="64" y="228" width="140" height="8" rx="4" fill="#3A4663"/>

    <!-- trackpad hint -->
    <rect x="78" y="320" width="224" height="90" rx="18" fill="#121A2B" stroke="#2A3348" stroke-width="2"/>
    <text x="190" y="372" text-anchor="middle" font-family="ui-sans-serif, system-ui, sans-serif" font-size="16" fill="#6B7A99">Trackpad</text>
  </g>
</svg>
EOF

echo "==> $OUT"
