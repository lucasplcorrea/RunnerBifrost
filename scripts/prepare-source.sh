#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
client_dir="$(cd -- "${script_dir}/.." && pwd)"
lock_file="${client_dir}/upstream.lock"

usage() {
  echo "Uso: $0 DIRETORIO_DE_DESTINO" >&2
  exit 2
}

read_lock() {
  local key="$1"
  local value
  value="$(sed -n "s/^${key}=//p" "${lock_file}")"
  if [[ -z "${value}" ]]; then
    echo "Chave ausente em upstream.lock: ${key}" >&2
    exit 1
  fi
  printf '%s' "${value}"
}

[[ $# -eq 1 ]] || usage

destination="$1"
if [[ -e "${destination}" ]]; then
  echo "O destino já existe: ${destination}" >&2
  exit 1
fi

upstream_url="$(read_lock RUSTDESK_URL)"
upstream_tag="$(read_lock RUSTDESK_TAG)"
upstream_commit="$(read_lock RUSTDESK_COMMIT)"
hbb_common_commit="$(read_lock HBB_COMMON_COMMIT)"

echo "Clonando RustDesk ${upstream_tag}..."
git clone --filter=blob:none --no-checkout --branch "${upstream_tag}" "${upstream_url}" "${destination}"
git -C "${destination}" checkout --detach "${upstream_commit}"

actual_commit="$(git -C "${destination}" rev-parse HEAD)"
if [[ "${actual_commit}" != "${upstream_commit}" ]]; then
  echo "Commit inesperado do RustDesk: ${actual_commit}" >&2
  exit 1
fi

echo "Inicializando submódulos..."
git -C "${destination}" submodule update --init --recursive

actual_hbb_common_commit="$(git -C "${destination}/libs/hbb_common" rev-parse HEAD)"
if [[ "${actual_hbb_common_commit}" != "${hbb_common_commit}" ]]; then
  echo "Commit inesperado de hbb_common: ${actual_hbb_common_commit}" >&2
  exit 1
fi

echo "Validando e aplicando patches do BifrostRemote..."
for patch_file in "${client_dir}"/patches/*.patch; do
  git -C "${destination}" apply --check "${patch_file}"
  git -C "${destination}" apply "${patch_file}"
done

# Marca da BC2C: ícones, logotipos e rótulo do instalador, gerados por
# branding/generate.py. Os caminhos dentro de branding/files/ são os da fonte.
echo "Aplicando a marca da BC2C..."
(cd "${client_dir}/branding/files" && find . -type f -print0) | while IFS= read -r -d '' asset; do
  target="${destination}/${asset#./}"
  mkdir -p "$(dirname "${target}")"
  cp "${client_dir}/branding/files/${asset#./}" "${target}"
done

echo "Fonte preparada em ${destination}"
echo "Nenhum binário foi compilado."
