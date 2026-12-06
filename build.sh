
name: build

on:
  workflow_dispatch:
    inputs:
      desktop:
        description: "Desktop, \"all\" builds every desktop"
        type: choice
        options:
          - all
          - kde
          - gnome
          - sway
          - budgie
          - cosmic
        default: all
      variant:
        description: "GPU variant, \"all\" builds the three image families"
        type: choice
        options:
          - all
          - generic
          - nvidia
          - nvidia-legacy
        default: all
      stop_after:
        description: "Stop after this stage (all = finish the image)"
        type: choice
        options:
          - all
          - base
          - repos
          - kernel
          - driver
          - desktop
        default: all
      push:
        description: "Push the result to ghcr.io"
        type: boolean
        default: false
      chunkah:
        description: "Rechunk the final image with Chunkah"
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
  prepare:
    name: prepare
    runs-on: ubuntu-24.04
    outputs:
      machines: ${{ steps.list.outputs.machines }}
      stop: ${{ steps.list.outputs.stop }}
      push: ${{ steps.list.outputs.push }}
      chunkah: ${{ steps.list.outputs.chunkah }}

    steps:
      - name: Resolve the machine matrix
        id: list
        shell: bash
        env:
          DESKTOP: ${{ github.event_name == 'workflow_dispatch' && inputs.desktop || 'all' }}
          VARIANT: ${{ github.event_name == 'workflow_dispatch' && inputs.variant || 'all' }}
          STOP: ${{ github.event_name == 'workflow_dispatch' && inputs.stop_after || 'all' }}
          PUSH: ${{ github.event_name == 'workflow_dispatch' && inputs.push || 'false' }}
          CHUNKAH: ${{ github.event_name == 'workflow_dispatch' && inputs.chunkah || 'false' }}
        run: |
          set -euo pipefail

          desktops_all=(kde gnome sway budgie cosmic)
          variants_all=(generic nvidia nvidia-legacy)

          if [ "$DESKTOP" = "all" ]; then
            desktops=("${desktops_all[@]}")
          else
            desktops=("$DESKTOP")
          fi

          if [ "$VARIANT" = "all" ]; then
            variants=("${variants_all[@]}")
          else
            variants=("$VARIANT")
          fi

          list=()

          for d in "${desktops[@]}"; do
            for v in "${variants[@]}"; do
              if [ "$v" = "generic" ]; then
                list+=("\"$d\"")
              else
                list+=("\"$d-$v\"")
              fi
            done
          done

          machines="[$(IFS=,; echo "${list[*]}")]"

          echo "machines=$machines" >> "$GITHUB_OUTPUT"
          echo "stop=$STOP" >> "$GITHUB_OUTPUT"
          echo "push=$PUSH" >> "$GITHUB_OUTPUT"
          echo "chunkah=$CHUNKAH" >> "$GITHUB_OUTPUT"
          echo "building: $machines"

  build:
    name: build (${{ matrix.machine }})
    needs: prepare
    runs-on: ubuntu-24.04
    timeout-minutes: 180

    strategy:
      fail-fast: false
      matrix:
        machine: ${{ fromJSON(needs.prepare.outputs.machines) }}

    steps:
      - name: Checkout
        uses: actions/checkout@v5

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
        if: needs.prepare.outputs.push == 'true'
        run: |
          echo "${{ github.token }}" |
            podman login ghcr.io \
              -u "${{ github.actor }}" \
              --password-stdin

      - name: Validate configuration
        env:
          OWNER: ${{ github.repository_owner }}
          MACHINE: ${{ matrix.machine }}
        run: |
          python3 lib/resolve.py --check
          bash build.sh --owner "$OWNER" --machine "$MACHINE" --dry-run

      - name: Assemble
        env:
          OWNER: ${{ github.repository_owner }}
          MACHINE: ${{ matrix.machine }}
          STOP: ${{ needs.prepare.outputs.stop }}
          PUSH: ${{ needs.prepare.outputs.push }}
          CHUNKAH: ${{ needs.prepare.outputs.chunkah }}
        run: |
          set -euo pipefail

          args=(--owner "$OWNER")
          args+=(--machine "$MACHINE")

          if [ "$STOP" != "all" ]; then
            args+=(--stop-after "$STOP")
          fi

          if [ "$PUSH" = "true" ]; then
            args+=(--push)
          fi

          if [ "$CHUNKAH" = "true" ]; then
            args+=(--chunkah)
          fi

          bash build.sh "${args[@]}" 2>&1 | tee "build-$MACHINE.log"

      - name: Keep build logs
        if: always()
        uses: actions/upload-artifact@v6
        with:
          name: build-log-${{ matrix.machine }}-${{ github.run_id }}
          path: build-${{ matrix.machine }}.log
          if-no-files-found: ignore
          retention-days: 7

      - name: Show built images
        if: always()
        run: |
          podman images \
            --format '{{.Repository}}:{{.Tag}} {{.Size}}' |
            head -20
