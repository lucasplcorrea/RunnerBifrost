# BifrostRemote

Laboratório do cliente Windows da BC2C baseado no RustDesk OSS. O objetivo inicial é comprovar que um único `BifrostRemote.exe` pode coexistir com uma instalação convencional do RustDesk sem compartilhar identidade, serviço ou configuração.

Esta pasta não contém uma cópia do RustDesk. A versão upstream fica fixada em `upstream.lock`; `scripts/prepare-source.sh` baixa essa versão e aplica os patches locais em um diretório novo.

> **Onde este código vive.** A fonte da verdade é a pasta `remote-client/` do
> repositório interno do Bifrost (Forgejo da BC2C). O repositório público
> [lucasplcorrea/RunnerBifrost](https://github.com/lucasplcorrea/RunnerBifrost)
> recebe uma cópia exata dela, feita por `scripts/publish-github.sh`, e serve
> para compilar nas máquinas Windows do GitHub Actions e publicar o código das
> modificações, como exige a licença AGPL-3.0 do RustDesk. Nunca edite o
> repositório público diretamente: a próxima sincronização apaga a mudança.
> Veja [Repositório público e build automático](#repositório-público-e-build-automático).

## Escopo atual

- um único produto técnico: `BifrostRemote`;
- um único executável para uso portátil ou instalação gerenciada;
- identidade Windows e caminhos separados do RustDesk convencional;
- atualização automática upstream desabilitada;
- servidor e chave pública do hbbs da BC2C embutidos no build;
- nenhuma senha, token de matrícula ou chave privada embutida;
- nenhum MSI; o GitHub Actions gera os candidatos, mas a publicação em
  `/suporte` é sempre manual.

O agente e o inventário continuam pertencendo ao Bifrost. Os técnicos usam o RustDesk oficial apontado para o servidor da BC2C; o protocolo é o mesmo e o link `rustdesk://connect/<ID>` do Bifrost continua válido.

## Formas de entrega

O build gera um único `BifrostRemote-<versão>-lab-windows-x64-install.exe`:

| Entrega | Uso |
|---|---|
| O próprio `-install.exe` | Máquinas comuns. Como o nome termina em `install.exe`, o RustDesk abre a tela de instalação com **Aceitar e instalar** (serviço permanente, sem registro no Bifrost) e **Executar sem instalar** (atendimento pontual: o cliente informa o ID e nada fica instalado). |
| Bootstrapper do Bifrost, com perfil Windows de cliente **BifrostRemote** | Servidores e máquinas estratégicas: baixa a versão publicada em `/suporte`, valida o SHA-256 do manifesto, instala o mesmo executável como serviço sem tocar em um RustDesk existente, aplica uma senha individual, matricula o equipamento e mantém heartbeat com ID e versão reais. Use em produção somente depois que a matriz de coexistência passar. |

O instalador é publicado em `https://bifrost.bc2c.com.br/suporte`; o procedimento está na seção 12 de `docs/PUBLICACAO.md`, no repositório interno do Bifrost.

Se o navegador renomear o download (por exemplo `-install (1).exe`), o RustDesk abre a janela normal, que também mostra o ID e oferece a instalação. O padrão de aprovação do upstream é mantido: o técnico entra com a senha temporária ou permanente, ou o cliente clica em **Aceitar**.

## Isolamento do RustDesk oficial

O RustDesk deriva serviço, IPC, pasta de configuração, chave de desinstalação, atalhos, regra de firewall, protocolo de URL e impressora de `APP_NAME`. O patch `0001` fixa `APP_NAME = "BifrostRemote"`, renomeia o `RuntimeBroker` e restringe a limpeza de instaladores de atualização e scripts antigos aos arquivos do próprio produto: o serviço roda como SYSTEM e compartilha `C:\Windows\Temp` com o RustDesk oficial.

O patch `0002` renomeia o executável Flutter para `BifrostRemote.exe`. Sem ele:

- o instalador copia `rustdesk.exe`, mas registra o serviço em `BifrostRemote.exe`;
- `taskkill /IM RustDesk.exe`, executado pelo instalador, desinstalador e atualizador oficiais, encerra também o BifrostRemote;
- o empacotador portátil extrai em `%LOCALAPPDATA%\rustdesk`, a mesma pasta do RustDesk portátil oficial, e a apaga ao instalar.

Ainda são compartilhados os drivers de monitor virtual (`usbmmidd` e `RustDeskIddDriver`) e os certificados de teste removidos por `--uninstall-cert`: a desinstalação de qualquer um dos produtos pode removê-los para o outro.

## Repositório público e build automático

O cliente Flutter só compila no Windows; não existe compilação cruzada a partir
do Linux. Para não depender de uma VM, o build roda nas máquinas Windows
gratuitas do GitHub Actions, no repositório público RunnerBifrost.

### O que vai para o repositório público

Somente o conteúdo versionado desta pasta: patches, travas de versão, scripts,
workflows, este README e a licença. O servidor `rustdesk.bc2c.com.br` e a chave
pública do hbbs aparecem no workflow porque o cliente precisa deles e eles já
vão dentro de todo instalador distribuído. Nenhuma senha, token, `.env` ou
chave privada pode entrar nesta pasta; o RunnerBifrost não usa nenhum segredo.

Os commits públicos são feitos em nome de "BC2C Tecnologia", com o e-mail
definido em `git config bifrost.runnerEmail` (use o noreply do GitHub), para
não expor e-mails corporativos.

### Fluxo de uma versão

1. Altere esta pasta no Bifrost, faça commit e envie ao Forgejo.
2. Sincronize o repositório público, a partir da raiz do Bifrost:

   ```bash
   remote-client/scripts/publish-github.sh
   ```

   O script recusa alterações não commitadas e commits que ainda não estão em
   `origin/main`, para que o commit citado no repositório público sempre
   exista no Forgejo. O push dispara o workflow **Check BifrostRemote**, que
   confere em um minuto se os patches ainda se aplicam.
3. Gere um candidato: no GitHub, abra **Actions → Build BifrostRemote → Run
   workflow**. Em cerca de uma hora o instalador, o `.sha256` e o manifesto
   ficam disponíveis por 30 dias em **Artifacts**, na página da execução.
4. Teste o candidato na VM, com a matriz de coexistência quando a versão do
   RustDesk ou os patches mudarem.
5. Aprovado o candidato, crie a release pública com uma tag
   `v<versão do RustDesk>-bc2c.<N>`, começando em 1 para cada versão do
   RustDesk:

   ```bash
   remote-client/scripts/publish-github.sh --tag 1   # gera v1.5.3-bc2c.1
   ```

   O workflow compila de novo a partir da tag e cria a Release com os três
   arquivos. Um build da tag gera um binário novo, com SHA-256 diferente do
   candidato testado no passo 3; os patches e as versões fixadas são os
   mesmos, mas confira na VM que o instalador da Release abre e conecta.
6. Publique o instalador da Release em `bifrost.bc2c.com.br/suporte` pela
   seção 12 de `docs/PUBLICACAO.md` do Bifrost.

O workflow recusa uma tag que não corresponda ao `RUSTDESK_TAG` de
`upstream.lock`. O cache de Flutter, vcpkg e ferramentas Cargo fica no cache do
GitHub Actions (limite de 10 GB por repositório) e é renovado quando
`build.lock` ou `upstream.lock` mudam; a compilação do Rust sempre começa do
zero.

### Aviso de nova versão do RustDesk

Todo dia, o workflow **Check BifrostRemote** compara `upstream.lock` com a
última release do RustDesk. Se houver versão nova, ele abre uma issue no
RunnerBifrost dizendo se cada patch se aplica sem ajuste. Ative as
notificações do repositório no GitHub (**Watch → Custom → Issues**) para
recebê-las.

O GitHub desativa agendamentos em repositórios públicos sem atividade por 60
dias e avisa por e-mail. Se isso acontecer, reative em **Actions → Check
BifrostRemote → Enable workflow**.

## Atualizar para uma nova versão do RustDesk

1. Leia as mudanças da versão nova no instalador, desinstalador e atualizador
   do Windows (`src/platform/windows.rs`, `src/core_main.rs` e afins),
   procurando nomes fixos como `rustdesk.exe`, `RustDesk`, pastas temporárias
   ou `taskkill`: eles podem quebrar o isolamento descrito acima.
2. Atualize `upstream.lock` com a tag, o commit do RustDesk e o commit de
   `libs/hbb_common`.
3. Rode `scripts/prepare-source.sh` em um diretório novo. Se um patch falhar,
   aplique-o com `git apply --reject`, ajuste os trechos rejeitados e gere o
   patch novamente com `git diff` na fonte preparada.
4. Compare as versões de Rust, LLVM, Flutter, vcpkg, ponte e engine do CI
   oficial (`.github/workflows/flutter-build.yml` da tag) com `build.lock` e
   atualize o que mudou, incluindo os SHA-256.
5. Faça commit no Bifrost, sincronize, gere um candidato e repita na VM os
   passos 1, 4 e 6 da matriz de coexistência antes de criar a tag.

## Preparar a fonte

Execute fora da árvore do Bifrost:

```bash
./remote-client/scripts/prepare-source.sh /tmp/bifrost-remote-rustdesk
```

O script:

1. clona a tag fixada do RustDesk;
2. confirma o commit do RustDesk e do `hbb_common`;
3. valida todos os patches com `git apply --check`;
4. aplica os patches;
5. não compila nem publica artefatos.

## Compilar no Windows

O caminho normal é o GitHub Actions. Compile manualmente numa VM apenas para
investigar uma falha do workflow ou testar uma mudança antes do commit.

O build do cliente Flutter exige Windows x64 com:

- Visual Studio 2022 com **Desktop development with C++** e, em **Componentes
  individuais**, MSVC v142, C++ CMake tools for Windows e Windows 10/11 SDK;
- Git for Windows;
- Python 3 com `pip`;
- Rustup;
- LLVM 15.0.6, com `LIBCLANG_PATH` apontando para seu diretório `bin`.
- Modo de Desenvolvedor do Windows habilitado para permitir os links simbólicos
  exigidos pelos plugins Flutter.

As versões do Rust, Flutter, vcpkg, bridge e engine estão fixadas em `build.lock`. Flutter e vcpkg são baixados para um cache isolado e todos os arquivos externos com hash conhecido são verificados antes do uso.

Primeiro prepare a fonte pelo Git Bash:

```bash
./remote-client/scripts/prepare-source.sh C:/BifrostBuild/rustdesk
```

Depois execute no PowerShell:

```powershell
.\remote-client\scripts\build-windows.ps1 `
  -SourceDirectory C:\BifrostBuild\rustdesk `
  -OutputDirectory C:\BifrostBuild\artifacts `
  -RendezvousServer rustdesk.bc2c.com.br `
  -ServerKey "<conteúdo de id_ed25519.pub do hbbs>"
```

`-RendezvousServer` e `-ServerKey` são obrigatórios no build completo e devem
ser os mesmos valores de `RUSTDESK_SERVER_HOST` e `RUSTDESK_SERVER_KEY` do
Bifrost. A chave é pública. O script grava os dois valores nas constantes
`RENDEZVOUS_SERVERS` e `RS_PUB_KEY` de `libs/hbb_common/src/config.rs` na fonte
preparada; o arquivo só é regravado quando os valores mudam, preservando o
cache do Cargo.

Antes de iniciar downloads e compilação, é possível validar em poucos segundos a
fonte preparada, a identidade BifrostRemote, o LLVM, MSVC v142, CMake, Windows
SDK e o workload C++ do Visual Studio:

```powershell
.\remote-client\scripts\build-windows.ps1 `
  -SourceDirectory C:\BifrostBuild\rustdesk `
  -PreflightOnly
```

O preflight não gera um executável e não substitui a prova de coexistência. O
build completo é necessário somente para produzir um novo candidato do cliente;
o mesmo binário genérico poderá depois ser configurado e matriculado por cliente
pelo bootstrapper do Bifrost.

Se o preflight informar que links simbólicos não estão disponíveis, abra a
configuração correspondente e habilite **Modo de Desenvolvedor**:

```powershell
start ms-settings:developers
```

Ao final, o build falha se `BifrostRemote.exe` não tiver sido gerado, se ainda
existir `rustdesk.exe` na saída do Flutter, se `librustdesk.dll` não contiver o
servidor e a chave informados (ou ainda contiver `rs-ny.rustdesk.com`) ou se o
pacote portátil não iniciar `BifrostRemote.exe`.

O resultado esperado é:

- `BifrostRemote-1.5.3-lab-windows-x64-install.exe`;
- o arquivo `.sha256` correspondente;
- `BifrostRemote-1.5.3-lab-windows-x64.manifest.json`, com commits do upstream e do Bifrost, hashes dos patches, servidor, serviço, executável e estado de assinatura.

Esses artefatos não têm assinatura Authenticode. Publique em `/suporte` somente
instaladores testados na VM.

Na primeira execução, o script desabilita a telemetria nos SDKs Flutter isolados
do laboratório antes de consultar os metadados de versão. Isso evita que o banner
inicial do Flutter contamine a saída JSON usada para validar as versões fixadas.
As oito etapas do build são identificadas com horário. A resolução das
dependências Dart usa saída detalhada para indicar qual acesso a `pub.dev` ou
GitHub está em andamento. O SDK Flutter usado para gerar a ponte também é
adicionado ao `PATH` dos subprocessos do gerador; não é necessário configurar
Flutter globalmente no Windows. O patch aplicado ao SDK Flutter é idempotente:
execuções posteriores reconhecem e reutilizam corretamente o SDK já modificado.

## Matriz de coexistência da instalação permanente

`scripts/coexistence-snapshot.ps1` registra o que cada produto tem na máquina
e compara dois registros. Ele cobre serviços (estado, caminho e PID),
processos, arquivos com SHA-256 (exceto logs), ID e servidor configurados,
chaves de desinstalação, protocolo de URL, firewall, impressora remota e, como
"Compartilhado", os drivers de monitor virtual e os certificados de teste.

Em uma comparação, `-Operated` indica o produto que sofreu a operação. Qualquer
mudança em outro produto é FALHA, inclusive processos ou serviço com PID novo,
que é o sintoma de um `taskkill` indevido. Use `-AllowRestart` somente após
reiniciar o Windows. Mudanças em recursos compartilhados aparecem como ATENÇÃO.
O script termina com código 1 quando há falha.

Prepare uma VM Windows com o RustDesk oficial instalado como serviço, ligado a
outro servidor, e copie para ela o script e o `-install.exe`. Antes do passo 0,
confirme no resumo do retrato que o RustDesk aparece com `serviço: Running` e
processos em execução, e que o BifrostRemote aparece com `serviço: não
instalado`; restos de testes anteriores em `%APPDATA%`, `%LOCALAPPDATA%` e no
perfil LocalService devem ser apagados antes de instalar o RustDesk oficial,
porque ele reaproveita a configuração encontrada.
Em um PowerShell como Administrador, a partir da pasta do script:

| Passo | Operação | Retrato | Comparação |
|---|---|---|---|
| 0 | Nenhuma | `-Label 00-base` | |
| 1 | Abrir o `-install.exe`, clicar em **Aceitar e instalar** e aguardar o serviço `BifrostRemote` | `-Label 01-bifrost-instalado` | `-Before 00-base -After 01-bifrost-instalado -Operated BifrostRemote` |
| 2 | Conectar nos dois ao mesmo tempo, a partir de técnicos diferentes, e desconectar | `-Label 02-conexoes` | `-Before 01-bifrost-instalado -After 02-conexoes` |
| 3 | Reiniciar o Windows; depois do retrato, criar um snapshot da VM | `-Label 03-reboot` | `-Before 02-conexoes -After 03-reboot -AllowRestart` |
| 4 | Instalar por cima uma versão mais nova do RustDesk oficial | `-Label 04-rustdesk-atualizado` | `-Before 03-reboot -After 04-rustdesk-atualizado -Operated RustDesk` |
| 5 | Desinstalar o BifrostRemote | `-Label 05-bifrost-removido` | `-Before 04-rustdesk-atualizado -After 05-bifrost-removido -Operated BifrostRemote` |
| 6 | Voltar ao snapshot da VM do passo 3 e desinstalar o RustDesk oficial | `-Label 06-rustdesk-removido` | `-Before 03-reboot -After 06-rustdesk-removido -Operated RustDesk` |

Exemplo dos passos 0 e 1:

```powershell
.\coexistence-snapshot.ps1 -Label 00-base
# instalar o BifrostRemote
.\coexistence-snapshot.ps1 -Label 01-bifrost-instalado
.\coexistence-snapshot.ps1 -Before 00-base -After 01-bifrost-instalado -Operated BifrostRemote
```

Os retratos ficam em `C:\BifrostSnapshots` (altere com `-OutputDirectory`). Em
cada comparação, o retrato aceita o rótulo ou o caminho do arquivo. Além da
comparação, confirme manualmente nos passos 2 e 3 que os dois produtos aceitam
conexões. O passo 4 é o que revela se o instalador oficial encerra os
processos do BifrostRemote.

Não integrar o BifrostRemote ao bootstrapper do Bifrost antes de todos esses
passos terminarem sem FALHA.

## Estado de validação

Os patches são baseados no RustDesk 1.5.3. As versões de Rust, LLVM, Flutter,
vcpkg, ponte e engine de `build.lock` são as mesmas do CI oficial da 1.5.3.

Com a 1.5.0, o patch `0002` e o servidor embutido, o build gerou
`BifrostRemote.exe` e o uso sem instalação foi validado: criou apenas processos
e pastas do BifrostRemote, rodou em paralelo a um RustDesk de outra empresa
ligado a um servidor privado sem alterá-lo e aceitou conexões do RustDesk
oficial apontado para a BC2C, por senha temporária e por **Aceitar**, inclusive
de fora da rede da BC2C.

A instalação permanente desse build passou na matriz, em 25/11/2026, sem
nenhuma FALHA:

- instalar o BifrostRemote não alterou o RustDesk oficial (passo 1);
- conexões simultâneas nos dois produtos, com telas de aprovação e chat
  separados, e senhas permanentes diferentes em cada um (passo 2, conferido
  manualmente);
- atualizar o RustDesk oficial de 1.5.1 para 1.5.3 não reiniciou nenhum
  processo nem o serviço do BifrostRemote (passo 4);
- desinstalar e reinstalar o BifrostRemote não alterou o RustDesk oficial, e o
  ID do BifrostRemote se manteve, porque a configuração sobrevive à
  desinstalação (passo 5);
- desinstalar o RustDesk oficial não alterou o BifrostRemote, e uma sessão
  aberta pelo BifrostRemote durante a desinstalação não caiu (passo 6).

Os drivers de monitor virtual e os certificados de teste não chegaram a ser
instalados, então a remoção compartilhada descrita acima não foi exercitada.

A 1.5.3 reescreveu o instalador do Windows. A revisão do código novo não
encontrou outros nomes fixos que afetem o isolamento: processos continuam sendo
encerrados por `{APP_NAME}.exe`, o controle de serviço recebe `APP_NAME` e as
pastas temporárias novas levam UUID no nome. O build da 1.5.3 ainda precisa
passar novamente pela matriz, ao menos nos passos 1, 4 e 6, antes de ser
publicado em `/suporte`.
