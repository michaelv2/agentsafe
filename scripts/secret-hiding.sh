#!/usr/bin/env bash
# Shared secret-file discovery for the throwaway launchers. Lists files that
# must be masked with /dev/null and rejects symlinks that would bypass masking.

secret_name_matches() {
    local rel="$1"
    local base="${rel##*/}"

    case "${base}" in
        .env|.env~|.envrc|.envrc.*|.netrc|.bashrc_env|.bashrc_env~) return 0 ;;
        .npmrc|.pypirc|.pgpass|git-credentials|credentials|token) return 0 ;;
        .env.*)
            [[ "${base}" == ".env.example" ]] && return 1
            return 0
            ;;
        .credentials*|.git-credentials*) return 0 ;;
        *.pem|*.key|*.p12|*.pfx|*.jks|*.kdbx|*.gpg) return 0 ;;
        *credentials*.json) return 0 ;;
        id_rsa*|id_ed25519*|id_ecdsa*|id_dsa*) return 0 ;;
        secrets.*|*.secret) return 0 ;;
    esac
    case "/${rel}" in
        */.aws/credentials|*/.docker/config.json|*/.kube/config|*/.git/config) return 0 ;;
    esac
    return 1
}

find_secret_paths() {
    local root="$1"
    find "${root}" -type f \( \
        -name .env -o \( -name '.env.*' ! -name .env.example \) -o -name '.env~' \
        -o -name .envrc -o -name '.envrc.*' \
        -o -name .netrc -o -name .bashrc_env -o -name '.bashrc_env~' \
        -o -name .npmrc -o -name .pypirc -o -name .pgpass \
        -o -name '*.pem' -o -name '*.key' -o -name '*.p12' -o -name '*.pfx' \
        -o -name '*.jks' -o -name '*.kdbx' -o -name '*.gpg' \
        -o -name '*credentials*.json' -o -name '.credentials*' -o -name '.git-credentials*' \
        -o -name git-credentials -o -name credentials -o -name token \
        -o -name 'id_rsa*' -o -name 'id_ed25519*' -o -name 'id_ecdsa*' -o -name 'id_dsa*' \
        -o -name 'secrets.*' -o -name '*.secret' \
        -o -path '*/.aws/credentials' -o -path '*/.docker/config.json' \
        -o -path '*/.kube/config' -o -path '*/.git/config' \
    \) -print0 2>/dev/null
}

# Reject secret-named symlinks in mounted projects, and any symlink in a mounted
# project that resolves into the container's secret-bearing home/runtime paths.
# Benign absolute links (e.g. a host .venv's /usr/bin/python3) are left alone.
validate_secret_symlinks() {
    local root="$1"
    shift
    local projects=("$@")
    local f rel p target link_dir resolved proj_root

    for p in "${projects[@]}"; do
        while IFS= read -r -d '' f; do
            rel="${f#"${root}/${p}/"}"
            if secret_name_matches "${rel}"; then
                echo "Error: secret-named symlink is not allowed: ${f}" >&2
                return 1
            fi
        done < <(find "${root}/${p}" -type l -print0 2>/dev/null)
    done

    for p in "${projects[@]}"; do
        proj_root="/workspace/projects/${p}"
        while IFS= read -r -d '' f; do
            rel="${f#"${root}/${p}/"}"
            target="$(readlink -- "${f}" 2>/dev/null || true)"
            link_dir="${proj_root}"
            if [[ "$(dirname -- "${rel}")" != "." ]]; then
                link_dir="${proj_root}/$(dirname -- "${rel}")"
            fi
            if [[ "${target}" == /* ]]; then
                resolved="$(realpath -m -- "${target}" 2>/dev/null || printf '%s' "${target}")"
            else
                resolved="$(realpath -m -- "${link_dir}/${target}" 2>/dev/null || printf '%s' "${link_dir}/${target}")"
            fi
            case "${resolved}" in
                /home/claude|/home/claude/*|/root|/root/*|/run/agentsafe|/run/agentsafe/*)
                    echo "Error: symlink points at protected container path in '${p}': ${f} -> ${target}" >&2
                    return 1
                    ;;
            esac
        done < <(find "${root}/${p}" -type l -print0 2>/dev/null)
    done
    return 0
}
