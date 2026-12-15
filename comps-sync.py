
name: Sync Fedora Package Manifests

on:
  workflow_dispatch:

permissions:
  contents: write

jobs:
  sync:
    runs-on: ubuntu-latest
    container:
      image: fedora:45

    steps:
      - name: Checkout repository
        uses: actions/checkout@v4

      - name: Install dependencies
        run: |
          dnf install -y python3-libcomps python3-pyyaml git

      - name: Regenerate package manifests
        run: |
          python3 comps-sync.py --save comps-f45.xml.in

      - name: Commit generated manifests
        env:
          GH_TOKEN: ${{ github.token }}
        run: |
          git -C "$GITHUB_WORKSPACE" config user.name "github-actions[bot]"
          git -C "$GITHUB_WORKSPACE" config user.email "41898282+github-actions[bot]@users.noreply.github.com"
          git -C "$GITHUB_WORKSPACE" add packages/
          git -C "$GITHUB_WORKSPACE" commit -m "Sync Fedora 45 package manifests" || echo "No changes"
          git -C "$GITHUB_WORKSPACE" push
