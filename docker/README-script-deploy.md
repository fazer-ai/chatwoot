# Instalar com o `deploy/chatwoot.sh`

O `deploy/chatwoot.sh` leva um servidor com Docker até o primeiro acesso, sem Coolify. Ele instala, atualiza, faz backup e restaura. Free e Pro usam o mesmo script. O script do Coolify gerado pelo hub continua existindo como caminho legado.

## O que ele sobe

Um projeto Compose com cinco serviços, numa pasta só (padrão `~/chatwoot`, troca com `--dir`):

| serviço | imagem |
| --- | --- |
| `rails` | `ghcr.io/fazer-ai/chatwoot:<tag>` (Free) ou `harbor.fazer.ai/chatwoot/fazer-ai/chatwoot-pro:<tag>` (Pro) |
| `sidekiq` | a mesma do `rails`, com o conector WhatsApp embutido (o padrão da imagem) |
| `postgres` | `ghcr.io/fazer-ai/pgvector:16` |
| `redis` | `redis:7-alpine` |
| `caddy` | `caddy:2-alpine`, nas portas 80 e 443, com certificado do Let's Encrypt |

Não existe serviço `baileys-api`: o canal WhatsApp nativo roda dentro do worker, como no `docker-compose.coolify.yaml`. A pasta guarda `compose.yaml`, `Caddyfile` e `.env` (modo 600, com os segredos gerados na instalação). Os serviços usam `restart: unless-stopped`, então um serviço que o script parou continua parado depois de um reboot. Backup, restore e update só enxergam o Postgres e o Redis da própria pilha, então o script lê a configuração resolvida (`docker compose config`) e se recusa a rodar quando o `rails` ou o `sidekiq` aponta para fora dela: `DATABASE_URL`, `POSTGRES_HOST`, `POSTGRES_PORT`, `POSTGRES_DATABASE`, `REDIS_URL`, `REDIS_SENTINELS` ou `WAC_DATABASE_URL`, venham do `.env` ou do `compose.override.yaml`. Mudança local vai num `compose.override.yaml`, nunca no `compose.yaml`: o `update` reescreve esse arquivo e se recusa a rodar se ele foi editado.

## Pré-requisitos

- Docker e o plugin Compose 2.24 ou mais novo. No Ubuntu: `apt install docker.io docker-compose-v2`, ou os pacotes do repositório da Docker.
- O domínio apontando para o servidor, com as portas 80 e 443 abertas, para o Caddy emitir o certificado.
- Só no Pro: o `docker login harbor.fazer.ai` que o cartão da licença mostra no app.fazer.ai, rodado antes do `install`, pelo mesmo usuário.

## Baixar

O script mora neste repo, e cada release tem o seu. Baixe o da versão que vai instalar:

```sh
curl -fsSLO https://raw.githubusercontent.com/fazer-ai/chatwoot/<release>/deploy/chatwoot.sh
```

`<release>` é uma tag do `fazer-ai/chatwoot`. As tags até `v4.20.3-fazer-ai.162` não têm o script. O mesmo arquivo instala o Pro: a versão do script não precisa bater com a da imagem.

## Instalar

Free, na release mais nova:

```sh
bash chatwoot.sh install
```

O script pergunta o domínio e o e-mail do certificado. Para não perguntar, passe `--domain` e `--email`. Sem `--version`, ele lê a release mais nova do `fazer-ai/chatwoot` no GitHub.

Pro:

```sh
docker login harbor.fazer.ai   # usuário e senha do cartão da licença
bash chatwoot.sh install --edition pro --version v4.20.3-fazer-ai-pro.182
```

Uma tag `-fazer-ai-pro.N` em `--version` já escolhe o Pro. Sem `--version`, o script lê a tag Pro mais nova do Harbor com o login do usuário. Se o login estiver num credential helper (Docker Desktop), ele não consegue ler, e pede o `--version`.

No fim, o script imprime a URL do primeiro acesso, onde se cria a conta de administrador. No Pro, a licença se liga pelo Super Admin, como numa instalação do Coolify: o script não liga a licença.

A primeira versão que o script aceita é a `v4.20.0-fazer-ai.150` (Free) ou a `v4.20.0-fazer-ai-pro.171` (Pro), em install, update e restore. As anteriores guardam os pareamentos do WhatsApp num banco separado, que o backup não levaria, e as mais antigas não têm o `sidekiq.sh`.

A instalação recusa uma pasta que já existe e um projeto Compose ou volumes com o mesmo nome. Se o pull falhar, nada fica para trás e o mesmo comando roda de novo.

`--tls internal` troca o Let's Encrypt pelo certificado da autoridade interna do Caddy. Serve para testar sem DNS público, nunca para produção.

## Atualizar

```sh
bash chatwoot.sh update                                 # release mais nova da mesma edição
bash chatwoot.sh update --version v4.20.3-fazer-ai.162  # uma release específica
```

O update baixa a imagem nova, para o Caddy, o `rails` e o `sidekiq` e só então faz o backup (`--no-backup` pula), então o backup é um ponto de volta exato: nada escreve no banco nem nas filas entre ele e a troca. O Chatwoot fica fora do ar do backup até a versão nova passar em todas as conferências, e só então o Caddy volta. As migrações rodam na subida do `rails`. O `sidekiq` novo só sobe depois que o `rails` respondeu e não há migração pendente. Se a versão nova não fica saudável antes disso, o script restaura o backup que acabou de tirar, o que também devolve a versão anterior, e sai com erro. Ele restaura mesmo quando nenhuma migração foi registrada, porque uma migração que falhou no meio pode deixar tabela ou índice para trás sem se registrar. Quando o `sidekiq` novo chegou a rodar, ele pode ter mandado mensagens que um restore repetiria, então o script deixa tudo parado, com ou sem migração na versão nova, e diz as duas saídas (corrigir e repetir o update, ou o `restore`). Com `--no-backup`, ele só troca a tag de volta quando nenhuma migração foi registrada, e avisa que não tem como provar que o banco ficou intacto. Com o banco migrado, deixa tudo parado. Voltar para uma versão mais antiga exige `--yes`, porque o banco pode ter migrações que ela não conhece.

Um update que falhou ou foi interrompido se retoma com o mesmo comando. Quando o `.env` já está na versão pedida, o script repete a subida na mesma ordem e com as mesmas conferências (`rails`, migrações, `sidekiq` e o Caddy por último), então o Chatwoot não volta ao ar com migração pendente.

## Backup e restore

```sh
bash chatwoot.sh backup                 # grava ~/chatwoot-backups/chatwoot-<data>.tar
bash chatwoot.sh restore <arquivo.tar>  # pede confirmação; --yes pula
```

O arquivo tem o banco (`pg_dump` no formato custom), o volume `storage` (anexos e uploads), um snapshot do Redis (as filas do Sidekiq), a versão que rodava e os checksums de tudo. O `backup` avulso roda com o app no ar, então uma escrita no meio pode cair numa parte e não nas outras. `--backup-dir` troca a pasta, e uma pasta criada pelo script nasce com modo 700. O backup não leva o `.env`: guarde uma cópia protegida dele fora do servidor, porque sem o `SECRET_KEY_BASE` original os dados cifrados do banco não abrem.

O restore confere o arquivo inteiro antes de mexer em qualquer coisa (checksums, o gzip dos uploads e o índice do dump), e funciona com a instalação parada. Depois para o app, restaura o banco num nome novo e os uploads numa pasta nova, e só troca os dados vivos quando os dois deram certo. O Redis volta ao snapshot do mesmo momento, para que as filas batam com o banco, e sobe a versão que gravou aquele banco, mesmo que a instalação esteja em outra.

Só um `backup`, `update` ou `restore` roda por vez em cada instalação. O segundo é recusado enquanto o primeiro não termina.

Um restore interrompido se retoma com o mesmo comando, em qualquer ponto. Os dois bancos trocam de nome numa transação só, e o que estava no ar fica guardado até tudo estar no lugar: o banco como `chatwoot_old` e os uploads em `.restore-old`, no volume `storage`. Enquanto o `chatwoot_old` existir, `backup` e `update` se recusam a rodar e dizem qual restore repetir. Se um upload não puder ser movido, o script para sem apagar nada.

## Chamadas de WhatsApp

As chamadas do canal nativo precisam de uma porta UDP publicada no `sidekiq`. Ponha num `compose.override.yaml`:

```yaml
services:
  sidekiq:
    ports:
      - "40000:40000/udp"
    environment:
      WAC_CALLS_UDP_PORT: "40000"
```

Libere a mesma porta no firewall. Atrás de NAT, defina também `WAC_CALLS_PUBLIC_IP` com o IPv4 público do servidor.

## E-mail

`MAILER_SENDER_EMAIL` e `RESEND_API_KEY`, ou as variáveis `SMTP_*`, vão no `.env`. O `.env` inteiro chega ao `rails` e ao `sidekiq`, então vale o mesmo para qualquer outra variável do Chatwoot, e o que não estiver lá fica com o padrão do Chatwoot. Depois de editar o `.env`, rode `docker compose up -d` na pasta da instalação.

## Testes

`bash deploy/test/chatwoot_sh_test.sh` cobre o que não precisa de Docker: comparação de tags, recusa de `latest`, o `.env` e a leitura da release mais nova. Ele também roda o ciclo de update, backup e restore num `docker` de mentira (`deploy/test/docker_stub.sh`), matando o script depois de cada chamada e repetindo o comando. O CI roda esse teste em toda PR que mexe em `deploy/`. O caminho inteiro se prova num Ubuntu limpo com Docker: install, update entre duas tags, update com falha e volta, backup e restore.
