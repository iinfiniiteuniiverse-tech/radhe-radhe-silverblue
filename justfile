# SPDX-FileCopyrightText: Fedora Atomic Desktops maintainers
# SPDX-License-Identifier: MIT

# This is a justfile. See https://github.com/casey/just
# This is only used for local development. The builds made on the Fedora
# infrastructure are run via Pungi in a Koji runroot.

# Just doesn't have a native dict type, but quoted bash dictionary works fine
pretty_names := '(
    [silverblue]="Silverblue"
    [kinoite]="Kinoite"
    [kinoite-mobile]="Kinoite"
    [sway-atomic]="Sway Atomic"
    [budgie-atomic]="Budgie Atomic"
    [cosmic-atomic]="COSMIC Atomic"
    [xfce-atomic]="XFCE Atomic"
    [base-atomic]="Base Atomic"
)'

# Define a 'release_ver' shortcut for use in recipes
release_ver := '''
"$(rpm-ostree compose tree --print-only "silverblue.yaml" | jq -r '."mutate-os-release"')"
'''

# Define a 'is_rawhide' shortcut for use in recipes
is_rawhide := '''
"$(rpm-ostree compose tree --print-only "silverblue.yaml" | jq -r '.repos[]')" == "fedora-rawhide"
'''

# Define a retry function for use in recipes
retry_function := '
retry() {
    if [[ "${#}" -lt 3 ]]; then
        echo "retry usage: <number of tries> <time between retries> <command> ..."
        return 1
    fi
    tries="${1}"
    sleep="${2}"
    shift 2
    for i in $(seq 1 ${tries}); do
        if [[ ${i} -gt 1 ]]; then
            # echo "[+] Command failed. Waiting for ${sleep} seconds"
            sleep ${sleep}
        fi
        # echo "[+] Running (try: ${i}): ${@}"
        if [[ "${1}" == "cosign" ]]; then
            # Workaround for cosign asking for a password and failing when there is no TTY open
            echo -n "" | "${@}" && r=0 && break || r=$?
        else
            "${@}" && r=0 && break || r=$?
        fi
    done
    return $r
}
'

# Default is to only validate the manifests
all: validate

# Basic validation to make sure the manifests are not completely broken
validate:
    ./ci/validate

branch:
    #!/bin/bash
    set -euo pipefail

    git checkout main

    version={{release_ver}}
    # Recipe will exit if branching the repo fails, such as if branch already exists
    git branch f${version}
    sed -i "s/${version}/$(( version + 1 ))/g" comps-sync.py README.md
    sed -i "s/releasever: ${version}/releasever: $(( version + 1 ))/" common.yaml
    git add comps-sync.py common.yaml README.md
    git commit -m "Update main branch to $(( version + 1 ))"

    git checkout f${version}
    sed -i --follow-symlinks "/- fedora-rawhide/d" *.yaml
    sed -i --follow-symlinks "s/# - fedora/- fedora/" *.yaml
    sed -i --follow-symlinks "s/# - updates/- updates/" *.yaml
    sed -i "s/releasever_ref: \"rawhide\"/releasever_ref: \"${version}\"/" common.yaml
    git add *.yaml
    git commit -m "Update configs for branch f${version}"

# Sync the manifests with the content from the Fedora comps repo
# Use a shallow clone, pull latest changes and save the result by default
[arg("checkonly", short="c", long="checkonly", value="true"), arg("nopull", short="n", long="nopull", value="true")]
comps checkonly="false" nopull="false":
    #!/bin/bash
    set -euo pipefail

    if [[ ! -d fedora-comps ]]; then
        git clone --depth 1 https://forge.fedoraproject.org/releng/fedora-comps.git
    else
        if [[ "{{nopull}}" == "false" ]]; then
            pushd fedora-comps > /dev/null || exit 1
            if [[ "$(git rev-parse --is-shallow-repository)" == "true" ]]; then
                git fetch --unshallow
            else
                git fetch
            fi
            git reset --hard origin/main
            popd > /dev/null || exit 1
        fi
    fi

    save=""
    if [[ "{{checkonly}}" == "false" ]]; then
        save="--save"
    fi
    version={{release_ver}}
    ./comps-sync.py ${save} fedora-comps/comps-f${version}.xml.in

# Output the processed manifest for a given variant (defaults to Silverblue)
manifest variant="silverblue":
    #!/bin/bash
    set -euo pipefail

    rpm-ostree compose tree --print-only --repo=repo {{variant}}.yaml

# Use COMPOSE_ID if set using an environment variable (notably in CI) or
# generate a fresh one in all other cases, notably for local builds
compose-id:
    #!/bin/bash
    set -euo pipefail

    if [[ -z ${COMPOSE_ID:+x} ]]; then
        echo "No 'COMPOSE_ID' env var set. Generating one."
        COMPOSE_ID="$(date '+%Y%m%d.0')"
    fi
    echo "${COMPOSE_ID}" > COMPOSE_ID
    echo "Using COMPOSE_ID: ${COMPOSE_ID}"

# Perform dependency resolution for a given variant (defaults to Silverblue)
compose-dry-run variant="silverblue":
    #!/bin/bash
    set -euxo pipefail

    mkdir -p repo cache logs
    if [[ ! -f "repo/config" ]]; then
        pushd repo > /dev/null || exit 1
        ostree init --repo . --mode=bare-user
        popd > /dev/null || exit 1
    fi

    rpm-ostree compose tree --unified-core --repo=repo --dry-run {{variant}}.yaml

# Alias/shortcut for compose-image command
compose variant="silverblue": (compose-image variant)

# Compose a variant using the legacy non container path (defaults to Silverblue)
compose-legacy variant="silverblue": compose-id
    #!/bin/bash
    set -euxo pipefail

    declare -A pretty_names={{pretty_names}}
    variant={{variant}}
    variant_pretty=${pretty_names[$variant]-}
    if [[ -z $variant_pretty ]]; then
        echo "Unknown variant"
        exit 1
    fi

    just validate > /dev/null || (echo "Failed manifest validation" && exit 1)

    mkdir -p repo cache logs
    if [[ ! -f "repo/config" ]]; then
        pushd repo > /dev/null || exit 1
        ostree init --repo . --mode=archive-z2
        popd > /dev/null || exit 1
    fi
    # Set option to reduce fsync for transient builds
    ostree --repo=repo config set 'core.fsync' 'false'

    compose_id="$(< COMPOSE_ID)"
    version={{release_ver}}
    echo "Composing ${variant_pretty} ${version}.${compose_id} ..."

    ARGS=(
        "--repo=repo"
        "--cachedir=cache"
        "--unified-core"
        "--force-nocache"
    )
    CMD="rpm-ostree"
    if [[ ${EUID} -ne 0 ]]; then
        CMD="sudo rpm-ostree"
    fi

    ${CMD} compose tree "${ARGS[@]}" \
        --add-metadata-string="version=${variant_pretty} ${version}.${compose_id}" \
        "${variant}-ostree.yaml"

    if [[ ${EUID} -ne 0 ]]; then
        sudo chown --recursive "$(id --user --name):$(id --group --name)" repo cache
    fi

    ostree summary --repo=repo --update

# Compose an Ostree Native Container OCI image
compose-image variant="silverblue": compose-id
    #!/bin/bash
    set -euxo pipefail

    declare -A pretty_names={{pretty_names}}
    variant={{variant}}
    variant_pretty=${pretty_names[$variant]-}
    if [[ -z $variant_pretty ]]; then
        echo "Unknown variant"
        exit 1
    fi

    just validate > /dev/null || (echo "Failed manifest validation" && exit 1)

    mkdir -p cache

    compose_id="$(< COMPOSE_ID)"
    version={{release_ver}}
    echo "Composing ${variant_pretty} ${version}.${compose_id} ..."

    if [[ -z ${QUAY_EXPIRES_AFTER:+x} ]]; then
        # If not explicitly set, set the expiration time for images pushed to
        # quay.io to 4 weeks by default. Set this variable to set a shorter
        # value for builds from pull requests for example.
        QUAY_EXPIRES_AFTER="4w"
    fi

    ARGS=(
        "--cachedir=cache"
        "--initialize"
        "--label=quay.expires-after=${QUAY_EXPIRES_AFTER}"
        "--max-layers=256"
        "--force-nocache"
    )
    # To debug with gdb, use: gdb --args ...
    CMD="rpm-ostree"
    if [[ ${EUID} -ne 0 ]]; then
        CMD="sudo rpm-ostree"
    fi

    ${CMD} compose image "${ARGS[@]}" \
        "${variant}.yaml" \
        "${variant}.ociarchive"

# Clean up everything
clean-all:
    just clean-repo
    just clean-cache

# Only clean the ostree repo
clean-repo:
    rm -rf ./repo

# Only clean the package and repo caches
clean-cache:
    rm -rf ./cache

# Upload a container to a registry and sign it. Used in CI
upload-container variant="silverblue": compose-id setup-cosign
    #!/bin/bash
    set -euxo pipefail

    {{retry_function}}

    variant={{variant}}

    declare -A pretty_names={{pretty_names}}
    variant_pretty=${pretty_names[$variant]-}
    if [[ -z $variant_pretty ]]; then
        echo "Unknown variant"
        exit 1
    fi

    if [[ -z ${REGISTRY:+x} ]] || [[ -z ${RELEASE_REPO:+x} ]]; then
        echo "Skipping: No REGISTRY or RELEASE_REPO set"
        exit 1
    fi
    if [[ -z ${CI_REGISTRY_USER:+x} ]] || [[ -z ${CI_REGISTRY_PASSWORD:+x} ]]; then
        echo "Skipping: No CI_REGISTRY_USER or CI_REGISTRY_PASSWORD set"
        exit 1
    fi

    # Login to the registry
    retry 5 60 skopeo login \
        --username "${CI_REGISTRY_USER}" \
        --password "${CI_REGISTRY_PASSWORD}" \
        "${REGISTRY}"

    # Login to the registry again for cosign
    retry 5 60 skopeo login \
        --username "${CI_REGISTRY_USER}" \
        --password "${CI_REGISTRY_PASSWORD}" \
        --authfile="${HOME}/.docker/config.json" \
        "${REGISTRY}"

    compose_id="$(< COMPOSE_ID)"

    image="${REGISTRY}/${RELEASE_REPO}/${variant}"

    # Append architecture as suffix
    suffix="-$(arch)"

    # Support for the zstd:chunked format is not ready yet
    SKOPEO_ARGS=(
        "--retry-times" "3"
        "--dest-compress-format" "zstd"
        "--digestfile" "digest.${variant}"
    )

    if [[ {{is_rawhide}} ]]; then
        version="rawhide"
    else
        version={{release_ver}}
    fi

    # Push fully versioned tag (major version, build date/id, arch)
    retry 5 60 skopeo copy "${SKOPEO_ARGS[@]}" \
        "oci-archive:${variant}.ociarchive" \
        "docker://${image}:${version}.${compose_id}${suffix}"

    if [[ -n ${COSIGN_PRIVATE_KEY:+x} ]]; then
        # Decode private key
        printenv "COSIGN_PRIVATE_KEY" > private.key.b64
        base64 --decode private.key.b64 > private.key

        # Cleanup base64 encoded private key
        rm private.key.b64

        # Sign images recursively
        retry 5 60 cosign sign -y --key private.key "${image}@$(cat digest.${variant})"

        # Cleanup private key
        rm private.key
    fi

# Upload a container to an anonymous registry. Useful for local builds
upload-container-local variant="silverblue": compose-id
    #!/bin/bash
    set -euxo pipefail

    {{retry_function}}

    variant={{variant}}

    declare -A pretty_names={{pretty_names}}
    variant_pretty=${pretty_names[$variant]-}
    if [[ -z $variant_pretty ]]; then
        echo "Unknown variant"
        exit 1
    fi

    if [[ -z ${REGISTRY:+x} ]] || [[ -z ${RELEASE_REPO:+x} ]]; then
        echo "Skipping: No REGISTRY or RELEASE_REPO set"
        exit 1
    fi

    if [[ -n ${CI_REGISTRY_USER:+x} ]] || [[ -n ${CI_REGISTRY_PASSWORD+x} ]]; then
        # Login to the registry
        retry 5 60 skopeo login \
            --username "${CI_REGISTRY_USER}" \
            --password "${CI_REGISTRY_PASSWORD}" \
            "${REGISTRY}"
    fi

    compose_id="$(< COMPOSE_ID)"

    image="${REGISTRY}/${RELEASE_REPO}/${variant}"

    # Append architecture as suffix
    suffix="-$(arch)"

    # Support for the zstd:chunked format is not ready yet
    SKOPEO_ARGS=(
        "--retry-times" "3"
        "--dest-tls-verify=false"
        "--dest-compress-format" "zstd"
    )

    if [[ {{is_rawhide}} ]]; then
        version="rawhide"
    else
        version={{release_ver}}
    fi

    # Push fully versioned tag (major version, build date/id, arch)
    retry 5 60 skopeo copy "${SKOPEO_ARGS[@]}" \
        "oci-archive:${variant}.ociarchive" \
        "docker://${image}:${version}.${compose_id}${suffix}"

# Compose a variant and upload it. Used in CI
compose-upload variant="silverblue": \
        (compose-image variant) \
        (upload-container variant)

# Create a multi-arch manifest for a given variant, push it to a registry and sign it
multi-arch-manifest variant="silverblue": compose-id setup-cosign
    #!/bin/bash
    set -euxo pipefail

    {{retry_function}}

    variant={{variant}}

    declare -A pretty_names={{pretty_names}}
    variant_pretty=${pretty_names[$variant]-}
    if [[ -z $variant_pretty ]]; then
        echo "Unknown variant"
        exit 1
    fi

    if [[ -z ${REGISTRY:+x} ]] || [[ -z ${RELEASE_REPO:+x} ]]; then
        echo "Skipping: No REGISTRY or RELEASE_REPO set"
        exit 1
    fi
    if [[ -z ${CI_REGISTRY_USER:+x} ]] || [[ -z ${CI_REGISTRY_PASSWORD:+x} ]]; then
        echo "Skipping: No CI_REGISTRY_USER or CI_REGISTRY_PASSWORD set"
        exit 1
    fi

    # Login to the registry
    retry 5 60 skopeo login \
        --username "${CI_REGISTRY_USER}" \
        --password "${CI_REGISTRY_PASSWORD}" \
        "${REGISTRY}"

    # Login to the registry again for cosign
    retry 5 60 skopeo login \
        --username "${CI_REGISTRY_USER}" \
        --password "${CI_REGISTRY_PASSWORD}" \
        --authfile="${HOME}/.docker/config.json" \
        "${REGISTRY}"

    compose_id="$(< COMPOSE_ID)"

    image="${REGISTRY}/${RELEASE_REPO}/${variant}"

    if [[ {{is_rawhide}} ]]; then
        version="rawhide"
    else
        version={{release_ver}}
    fi

    # Create manifest with full version tags
    buildah manifest create "${image}:${version}.${compose_id}" \
            "${image}:${version}.${compose_id}-x86_64" \
            "${image}:${version}.${compose_id}-aarch64"

    # Push fully versioned dual arch manifest tag (major version, build date/id)
    retry 5 60 buildah manifest push \
        --digestfile "digest.${variant}.${compose_id}" \
        "${image}:${version}.${compose_id}" \
        "docker://${image}:${version}.${compose_id}"

    # Update "un-versioned" tag (only major version)
    retry 5 60 buildah manifest push \
        --digestfile "digest.${variant}.${version}" \
        "${image}:${version}.${compose_id}" \
        "docker://${image}:${version}"

    if [[ -n ${COSIGN_PRIVATE_KEY:+x} ]]; then
        # Decode private key
        printenv "COSIGN_PRIVATE_KEY" > private.key.b64
        base64 --decode private.key.b64 > private.key

        # Cleanup base64 encoded private key
        rm private.key.b64

        # Sign fully versionned manifest
        retry 5 60 cosign sign -y --key private.key "${image}@$(cat digest.${variant}.${compose_id})"

        # Sign release only manifest
        retry 5 60 cosign sign -y --key private.key "${image}@$(cat digest.${variant}.${version})"

        # Cleanup private key
        rm private.key
    fi

# Pull upstream cosign builds as it is not in Fedora yet. Used in CI
setup-cosign:
    #!/bin/bash
    set -euxo pipefail

    if [[ -f "/usr/bin/cosign" ]]; then
        echo "cosign already installed"
        exit 0
    fi

    if [[ -z ${COSIGN_PRIVATE_KEY:+x} ]]; then
        echo "Skipping cosign setup: No cosign private key found. Signing will be skipped"
        exit 0
    fi

    # Stay on 2.x.y for now until we do the work for cosign 3.x
    cosign_version="2.6.5"

    arch="$(arch)"
    if [[ "${arch}" == "x86_64" ]]; then
        cosign_hash="ceeefc3ee466c2454ca24824044643e741e4288051b323fcfef63169e28fbc47"
    elif [[ "${arch}" == "aarch64" ]]; then
        cosign_hash="6d488023c25496be4531d3a61560b44786d3c6715d056d987961ac47da4f7306"
    else
        echo "Unsupported"
        exit 1
    fi

    curl -O --location "https://github.com/sigstore/cosign/releases/download/v${cosign_version}/cosign-${cosign_version}-1.${arch}.rpm"
    echo "${cosign_hash}  cosign-${cosign_version}-1.${arch}.rpm" | sha256sum --check
    rpm -ivh --nosignature "cosign-${cosign_version}-1.${arch}.rpm"
