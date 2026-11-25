#!/usr/bin/env bash
# Copia o conteúdo de remote-client/ para o repositório público do runner.
#
# O repositório interno do Bifrost é a única fonte da verdade. O repositório
# público recebe uma cópia exata desta pasta, em um commit que cita o commit
# interno de origem, e nunca deve ser editado diretamente.
#
# Uso:
#   remote-client/scripts/publish-github.sh            # só sincroniza
#   remote-client/scripts/publish-github.sh --tag N    # sincroniza e cria v<RustDesk>-bc2c.N
#
# Variáveis opcionais:
#   RUNNER_REPOSITORY   destino (padrão: git@github.com:lucasplcorrea/RunnerBifrost.git)
#   RUNNER_GIT_NAME     autor dos commits públicos (padrão: BC2C Tecnologia)
#   RUNNER_GIT_EMAIL    e-mail dos commits públicos; se ausente, usa
#                       `git config bifrost.runnerEmail`
set -euo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
client_dir="$(cd -- "${script_dir}/.." && pwd)"
repository_root="$(git -C "${client_dir}" rev-parse --show-toplevel)"
destination="${RUNNER_REPOSITORY:-git@github.com:lucasplcorrea/RunnerBifrost.git}"
author_name="${RUNNER_GIT_NAME:-BC2C Tecnologia}"
author_email="${RUNNER_GIT_EMAIL:-$(git -C "${repository_root}" config --get bifrost.runnerEmail || true)}"

usage() {
  echo "Uso: $0 [--tag NÚMERO]" >&2
  exit 2
}

release_number=""
case "$#" in
  0) ;;
  2) [[ "$1" == "--tag" && "$2" =~ ^[1-9][0-9]*$ ]] || usage; release_number="$2" ;;
  *) usage ;;
esac

if [[ -z "${author_email}" ]]; then
  echo "Defina o e-mail público dos commits, por exemplo o noreply do GitHub:" >&2
  echo "  git config bifrost.runnerEmail <id>+<usuário>@users.noreply.github.com" >&2
  exit 1
fi

# Só publica um estado que existe no Forgejo, para que o commit citado no
# repositório público possa sempre ser encontrado.
if [[ -n "$(git -C "${repository_root}" status --porcelain -- remote-client)" ]]; then
  echo "remote-client/ tem alterações não commitadas." >&2
  exit 1
fi
source_commit="$(git -C "${repository_root}" rev-parse HEAD)"
git -C "${repository_root}" fetch --quiet origin
if ! git -C "${repository_root}" merge-base --is-ancestor "${source_commit}" origin/main; then
  echo "O commit ${source_commit} ainda não está em origin/main. Envie-o ao Forgejo antes." >&2
  exit 1
fi

work="$(mktemp -d)"
trap 'rm -rf -- "${work}"' EXIT

git clone --quiet "${destination}" "${work}/runner"
runner="${work}/runner"
if ! git -C "${runner}" rev-parse --verify --quiet HEAD >/dev/null; then
  git -C "${runner}" checkout --quiet -b main
fi

# Substitui tudo, exceto o .git do destino, pelo conteúdo versionado de
# remote-client/ no commit de origem. Arquivos não versionados nunca vão.
find "${runner}" -mindepth 1 -maxdepth 1 ! -name .git -exec rm -rf -- {} +
git -C "${repository_root}" archive "${source_commit}" remote-client | tar -x -C "${work}"
cp -a "${work}/remote-client/." "${runner}/"

git -C "${runner}" add --all
if git -C "${runner}" diff --cached --quiet; then
  echo "O repositório público já está igual a remote-client/ em ${source_commit:0:12}."
else
  git -C "${runner}" -c user.name="${author_name}" -c user.email="${author_email}" \
    commit --quiet -m "Sincroniza com o Bifrost ${source_commit:0:12}" \
    -m "Origem: remote-client/ no commit ${source_commit} do repositório interno do Bifrost."
  echo "Alterações enviadas:"
  git -C "${runner}" show --stat --format= HEAD
fi

refs=("HEAD:refs/heads/main")
if [[ -n "${release_number}" ]]; then
  upstream_tag="$(sed -n 's/^RUSTDESK_TAG=//p' "${runner}/upstream.lock")"
  tag="v${upstream_tag}-bc2c.${release_number}"
  if git -C "${runner}" rev-parse --verify --quiet "refs/tags/${tag}" >/dev/null; then
    echo "A tag ${tag} já existe no repositório público." >&2
    exit 1
  fi
  git -C "${runner}" -c user.name="${author_name}" -c user.email="${author_email}" \
    tag -a "${tag}" -m "BifrostRemote ${tag} (Bifrost ${source_commit:0:12})"
  refs+=("refs/tags/${tag}")
fi

git -C "${runner}" push --quiet origin "${refs[@]}"
echo "Publicado em ${destination}${release_number:+ com a tag ${tag}}."
