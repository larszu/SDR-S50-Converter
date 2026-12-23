#!/bin/sh
# Signiert und notarisiert Mac-Builds ohne electron-builder (PyInstaller, Rust).
# Quelle: lz-lizenz/signierung/mac-signieren.sh - Aenderungen dort, dann in die Repos kopieren.
#
# Secrets (Namen wie in lz-lizenz/docs/signierung.md):
#   MAC_CERT_P12_BASE64, MAC_CERT_PASSWORD, APPLE_API_KEY_P8_BASE64, APPLE_API_KEY_ID, APPLE_API_ISSUER
# Fehlt eines davon, wird ad hoc signiert und weitergebaut.
#
# Verwendung:
#   . packaging/mac-signieren.sh
#   lz_signiere "dist/Meine App.app" [entitlements.plist]
#   lz_notarisiere "release/Meine-App.dmg" [was geheftet wird, mehrere moeglich, sonst dieselbe Datei]
set -eu

LZ_SIGNIERT=0

if [ -n "${MAC_CERT_P12_BASE64:-}" ] && [ -n "${MAC_CERT_PASSWORD:-}" ] \
   && [ -n "${APPLE_API_KEY_P8_BASE64:-}" ] && [ -n "${APPLE_API_KEY_ID:-}" ] \
   && [ -n "${APPLE_API_ISSUER:-}" ]; then
  LZ_SIGNIER_ORDNER=$(mktemp -d)
  chmod 700 "$LZ_SIGNIER_ORDNER"
  LZ_SCHLUESSELBUND="$LZ_SIGNIER_ORDNER/bau.keychain-db"
  security list-keychains -d user | sed 's/^ *"//; s/" *$//' > "$LZ_SIGNIER_ORDNER/suchliste"

  # lz_suchliste [zusaetzlicher bund]: setzt die urspruengliche Suchliste, auf Wunsch mit unserem Bund davor.
  lz_suchliste() {
    while IFS= read -r _bund; do [ -z "$_bund" ] || set -- "$@" "$_bund"; done < "$LZ_SIGNIER_ORDNER/suchliste"
    security list-keychains -d user -s "$@"
  }

  lz_aufraeumen() {
    lz_suchliste >/dev/null 2>&1 || true
    security delete-keychain "$LZ_SCHLUESSELBUND" >/dev/null 2>&1 || true
    rm -rf "$LZ_SIGNIER_ORDNER"
  }
  trap lz_aufraeumen EXIT

  printf '%s' "$MAC_CERT_P12_BASE64" | tr -d '[:space:]' | base64 -D > "$LZ_SIGNIER_ORDNER/zert.p12"
  printf '%s' "$APPLE_API_KEY_P8_BASE64" | tr -d '[:space:]' | base64 -D > "$LZ_SIGNIER_ORDNER/schluessel.p8"

  # Eigener Schluesselbund: das Zertifikat landet nie im Anmeldebund des Laeufers.
  LZ_BUNDPASS=$(openssl rand -hex 32)
  security create-keychain -p "$LZ_BUNDPASS" "$LZ_SCHLUESSELBUND"
  # Ohne diese Zeile sperrt sich der Bund nach fuenf Minuten, mitten im Signieren.
  security set-keychain-settings -lut 21600 "$LZ_SCHLUESSELBUND"
  security unlock-keychain -p "$LZ_BUNDPASS" "$LZ_SCHLUESSELBUND"
  # codesign sucht in der Suchliste, --keychain allein genuegt nicht.
  lz_suchliste "$LZ_SCHLUESSELBUND"
  security import "$LZ_SIGNIER_ORDNER/zert.p12" -k "$LZ_SCHLUESSELBUND" -P "$MAC_CERT_PASSWORD" -T /usr/bin/codesign >/dev/null
  security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$LZ_BUNDPASS" "$LZ_SCHLUESSELBUND" >/dev/null
  unset LZ_BUNDPASS MAC_CERT_PASSWORD MAC_CERT_P12_BASE64 APPLE_API_KEY_P8_BASE64

  # Der Fingerabdruck ist eindeutig, auch wenn zwei Zertifikate gleich heissen.
  LZ_IDENTITAET=$(security find-identity -v -p codesigning "$LZ_SCHLUESSELBUND" \
    | sed -n 's/.*\([0-9A-F]\{40\}\) "Developer ID Application: .*/\1/p' | head -1)
  if [ -z "$LZ_IDENTITAET" ]; then
    echo "FEHLER: In der .p12 steckt kein gueltiges \"Developer ID Application\"." >&2
    exit 1
  fi
  LZ_SIGNIERT=1
  echo "macOS: Developer ID Application, Notarisierung mit notarytool"
else
  echo "macOS: kein vollstaendiger Satz Signier-Secrets - ad hoc signiert, nicht notarisiert"
fi

# Wie codesign, wiederholt aber, wenn der Zeitstempeldienst von Apple gerade nicht antwortet.
lz_codesign() {
  _versuch=1
  while ! _meldung=$(codesign --force --options runtime --timestamp --keychain "$LZ_SCHLUESSELBUND" \
                       --sign "$LZ_IDENTITAET" "$@" 2>&1); do
    case "$_meldung" in *[Tt]imestamp*) ;; *) _versuch=4 ;; esac
    if [ "$_versuch" -ge 4 ]; then echo "FEHLER: $_meldung" >&2; return 1; fi
    sleep $((_versuch * 5)); _versuch=$((_versuch + 1))
  done
}

# lz_signiere <app-bundle> [entitlements.plist]
lz_signiere() {
  if [ "$LZ_SIGNIERT" = 1 ]; then
    # Die Notarisierung verlangt, dass jede eingebettete Mach-O-Datei einzeln signiert ist.
    # Von innen nach aussen (nach Tiefe absteigend), weil das Signieren von Teilen eine aeussere
    # Signatur bricht. --deep ist zum Signieren abgekuendigt.
    find "$1" -type f -exec file {} + | grep 'Mach-O' | grep -v '(for architecture' | sed 's/: *Mach-O.*//' \
      | awk -F/ '{ print NF "\t" $0 }' | sort -rn | cut -f2- > "$LZ_SIGNIER_ORDNER/teile"
    while IFS= read -r _datei; do lz_codesign "$_datei"; done < "$LZ_SIGNIER_ORDNER/teile"
    # Entitlements gehoeren nur an das Bundle, nicht an jede Bibliothek.
    if [ -n "${2:-}" ]; then lz_codesign --entitlements "$2" "$1"; else lz_codesign "$1"; fi
    echo "  $(wc -l < "$LZ_SIGNIER_ORDNER/teile" | tr -d ' ') eingebettete Mach-O-Dateien signiert"
  else
    codesign --force --deep --sign - --timestamp=none "$1"
  fi
  codesign --verify --deep --strict "$1"
}

# lz_notarisiere <datei zum einreichen> [dateien zum anheften, sonst dieselbe]
# Ein Zip laesst sich einreichen, aber nicht heften: dann die Bundles nennen und danach neu packen.
# Gibt es gar kein Bundle (Ordner mit Programm), "-" angeben: notarisiert, macOS fragt beim ersten Start online nach.
lz_notarisiere() {
  [ "$LZ_SIGNIERT" = 1 ] || { echo "Notarisierung uebersprungen (ad hoc signiert)"; return 0; }
  _datei=$1; shift
  [ $# -gt 0 ] || set -- "$_datei"
  _antwort=$(xcrun notarytool submit "$_datei" --key "$LZ_SIGNIER_ORDNER/schluessel.p8" \
    --key-id "$APPLE_API_KEY_ID" --issuer "$APPLE_API_ISSUER" --wait --output-format json)
  # notarytool endet je nach Fassung auch bei "Invalid" mit 0, deshalb den Status selbst lesen.
  case "$_antwort" in
    *'"Accepted"'*) ;;
    *) echo "FEHLER: Notarisierung abgelehnt: $_antwort" >&2
       _id=$(printf '%s' "$_antwort" | sed -n 's/.*"id" *: *"\([^"]*\)".*/\1/p' | head -1)
       [ -z "$_id" ] || xcrun notarytool log "$_id" --key "$LZ_SIGNIER_ORDNER/schluessel.p8" \
         --key-id "$APPLE_API_KEY_ID" --issuer "$APPLE_API_ISSUER" >&2 || true
       return 1 ;;
  esac
  for _ziel in "$@"; do
    if [ "$_ziel" = - ]; then echo "  notarisiert, nichts zu heften: $_datei"; continue; fi
    xcrun stapler staple -q "$_ziel"
    xcrun stapler validate -q "$_ziel"
    echo "  notarisiert und geheftet: $_ziel"
  done
}
