# Hydra Currency Converter

A Mac app that adds a second currency to Hydra quote PDFs, using live exchange rates.

Quotes are read and changed on your Mac. They are never uploaded anywhere.

## Download

1. Open the [latest release](https://github.com/Tshack-hydra/hydra-currency-converter/releases/latest) and download `Hydra-Currency-Converter.zip`.
2. Unzip it and drag the app into Applications.
3. The first time, macOS will block it because it isn't signed by Apple. Open **System Settings → Privacy & Security**, scroll down and press **Open Anyway**.
   If that button is missing, run this in Terminal, then open the app:

       xattr -dr com.apple.quarantine "/Applications/Hydra Currency Converter.app"


Needs an Apple Silicon Mac (M1 or newer) on macOS 14 or later.

The app checks for a newer version each time it opens. **Download Update** installs it,
removes the old copy and reopens the app.

## Publishing an update

Make the change, raise the number in `VERSION`, then commit and push to `main`.
GitHub builds the app and publishes the release by itself.

**Never add PDFs or anything about a client.** `.gitignore` only allows the named code files.

## Building it yourself

    zsh build.sh

## Licence

AGPL-3.0, because the app is built on [PyMuPDF](https://github.com/pymupdf/PyMuPDF).
The Hydra name and logo belong to Hydra Design Limited and are not covered by the licence.
