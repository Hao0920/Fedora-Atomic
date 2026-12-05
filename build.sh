
name: build

on:
  workflow_dispatch:
    inputs:
      stop_after:
        description: "Stop after this stage (all = finish the image)"
        type: choice
        options:
          - all
          - base
          - driver
          - desktop
        default: all
      push:
        description: "Push the result to ghcr.io"
        type: boolean
        default: false
  schedule:
    - cron: "17 19 * * *"

permissions:
  contents: read
  packages: write

concurrency:
  group: build
  cancel-in-progress: false

jobs:
  build:
    runs-on: ubuntu-24.04
    timeout-minutes: 150

    steps:
      - name: Checkout
        uses: actions/checkout@v5

      - name: Resolve run options
        id: opts
        shell: bash
        run: |
          if [ "${{ github.event_name }}" = "workflow_dispatch" ]; then
            echo "stop=${{ inputs.stop_after }}" >> "$GITHUB_OUTPUT"
            echo "push=${{ inputs.push }}" >> "$GITHUB_OUTPUT"
          else
            echo "stop=all" >> "$GITHUB_OUTPUT"
            echo "push=false" >> "$GITHUB_OUTPUT"
          fi

      - name: Free disk space
        run: |
          avail() {
            df -BG --output=avail / | tail -1 | tr -dc '0-9'
          }

          echo "free before: $(avail) GB"

          if [ "$(avail)" -lt 30 ]; then
            echo "under 30 GB, dropping preinstalled SDKs"
            sudo rm -rf \
              /usr/share/dotnet \
              /usr/local/lib/android \
              /opt/ghc \
              /opt/hostedtoolcache/CodeQL \
              /usr/local/share/boost || true
          fi

          if [ "$(avail)" -lt 20 ]; then
            echo "still under 20 GB, purging toolchains"
            sudo apt-get -qq purge -y \
              '^llvm-.*' \
              '^temurin-.*' \
              '^mongodb-.*' \
              '^mysql-.*' || true
            sudo apt-get -qq autoremove -y || true
          fi

          echo "free after: $(avail) GB"

      - name: Install podman
        run: |
          sudo apt-get -qq update
          sudo apt-get -qq install -y \
            podman \
            uidmap \
            slirp4netns \
            fuse-overlayfs
          podman --version

      - name: Log in to ghcr.io
        if: steps.opts.outputs.push == 'true'
        run: |
          echo "${{ github.token }}" |
            podman login ghcr.io \
              -u "${{ github.actor }}" \
              --password-stdin

      - name: Validate configuration
        env:
          OWNER: ${{ github.repository_owner }}
        run: |
          python3 lib/resolve.py --check
          bash build.sh --owner "$OWNER" --dry-run

      - name: Assemble
        env:
          OWNER: ${{ github.repository_owner }}
          STOP: ${{ steps.opts.outputs.stop }}
          PUSH: ${{ steps.opts.outputs.push }}
        run: |
          set -euo pipefail
          set -o pipefail

          args=(--owner "$OWNER")

          if [ "$STOP" != "all" ]; then
            args+=(--stop-after "$STOP")
          fi

          if [ "$PUSH" = "true" ]; then
            args+=(--push)
          fi

          bash build.sh "${args[@]}" 2>&1 | tee build.log

      - name: Keep build logs
        if: always()
        uses: actions/upload-artifact@v4
        with:
          name: build-log-${{ github.run_id }}
          path: build.log
          if-no-files-found: ignore
          retention-days: 7

      - name: Show built images
        if: always()
        run: |
          podman images \
            --format '{{.Repository}}:{{.Tag}} {{.Size}}' |
            head -20
