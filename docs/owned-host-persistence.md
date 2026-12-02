# Persistência do ambiente em host próprio

## Escopo

O backup criptografado existente da branch `brunch_2027` continua inalterado. O novo arquivo Compose é opcional e destinado a Docker em um computador ou VM controlado pelo proprietário. Não modifica o runner hospedado do GitHub.

O arquivo base mantém os projetos em `/workspace` e as chaves de host SSH em um volume local. O override acrescenta um volume nomeado para `/home/dev`, preservando configurações do usuário e ferramentas instaladas nesse diretório após a recriação do container. O volume não é enviado ao GitHub nem incluído automaticamente no backup remoto.

## Ativação em host próprio

Com Docker Compose instalado e o arquivo `.env` local já configurado:

```bash
docker compose -f docker-compose.yml -f compose.persistence.yml config --quiet
docker compose -f docker-compose.yml -f compose.persistence.yml up -d --build
```

Não use `down -v` se quiser manter os volumes. Antes de ativar em um container existente, migre e faça backup dos dados do home atual: o novo volume não copia automaticamente modificações do container antigo.

## Limites e próximas etapas

- Declare pacotes APT, bibliotecas e ferramentas de sistema no Dockerfile versionado; eles serão reconstruídos, não copiados de um sistema em execução.
- Declare aplicações e volumes específicos por projeto no Compose. Bancos precisam de backups próprios, consistentes e testados.
- Não capture `/`, credenciais do provedor, sockets, dispositivos virtuais ou o diretório interno do daemon Docker.
- Snapshots completos de disco exigem uma VM própria e recurso de backup do provedor. Um volume Docker não equivale a um snapshot integral.
- O home pode conter credenciais do usuário; mantenha o volume local protegido e não o publique.

## Teste

```bash
bash tests/test-owned-host-persistence.sh devbox-fullstack:test
```

O teste valida a configuração combinada, escreve um arquivo fictício em um volume descartável, recria o container e verifica conteúdo, SHA-256, permissões e isolamento da imagem. Não acessa o backup real nem inicia SSH.

Referências: https://docs.docker.com/reference/compose-file/volumes/ e https://docs.docker.com/engine/storage/volumes/
