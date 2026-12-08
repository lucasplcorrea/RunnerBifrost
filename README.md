# RunnerBifrost

Build do **BifrostRemote**, cliente Windows de acesso remoto da BC2C Tecnologia
baseado no [RustDesk](https://github.com/rustdesk/rustdesk).

Este repositório contém apenas o necessário para compilar o cliente:

| Arquivo | Conteúdo |
|---|---|
| `upstream.lock` | versão e commit do RustDesk usados como base |
| `build.lock` | versões e hashes das ferramentas de build |
| `patches/` | modificações aplicadas sobre o RustDesk |
| `branding/` | ícones e logotipos da BC2C aplicados ao cliente |
| `scripts/` | preparação da fonte e build no Windows |
| `.github/workflows/` | build e verificações no GitHub Actions |

## Builds

- **Build BifrostRemote**: compila em `windows-2022`. Executado manualmente,
  guarda o instalador como artefato da execução; executado por uma tag
  `v<versão do RustDesk>-bc2c.<N>`, publica uma Release com o instalador, o
  pacote MSI (instalação por GPO), os SHA-256 e o manifesto do build. São dois
  jobs: Flutter x64 (Windows 10 ou mais novo) e sciter x86
  (`-legacy-x86-install.exe`, Windows 7 e Server 2008 R2), este último
  reproduzindo o job `build-for-windows-sciter` do RustDesk.
- **Check BifrostRemote**: confere se os patches se aplicam à versão fixada e,
  diariamente, abre uma issue quando o RustDesk publica uma versão nova.

## Código-fonte e licença

Distribuído sob a [AGPL-3.0](LICENSE), a mesma licença do RustDesk. O
código-fonte de cada Release é o RustDesk da versão indicada em `upstream.lock`
com os patches da tag correspondente.

Os logotipos e o nome BC2C em `branding/` são marcas da BC2C Tecnologia e não
são licenciados pela AGPL-3.0; não os use em outros produtos.

## Manutenção

Este repositório é sincronizado a partir de um repositório interno da BC2C.
Alterações feitas diretamente aqui são substituídas na próxima sincronização.
