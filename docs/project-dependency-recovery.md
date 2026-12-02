# Reconstrução declarativa do projeto

O manifesto `config/project-packages.txt` contém os pacotes de compilação e desenvolvimento já utilizados pelo projeto. O script de setup lê exclusivamente o manifesto versionado no checkout e não executa listas de pacotes oriundas de backups. Alterações de dependências devem ser revisadas no Git. O APT usa os repositórios configurados e assinados, sem permitir remoções na instalação. As versões dos pacotes dependem da distribuição e dos repositórios; isto não é um lockfile de versões.

O backup existente de `/home/runner` na branch `brunch_2027` não foi alterado. Configurações e dados específicos de projetos devem permanecer nos diretórios de trabalho abrangidos pelo backup, sem credenciais do provedor. Bancos de dados em execução precisam de exportações consistentes próprias. Não há captura integral de `/`, reinstalação de inventário do provedor ou restauração de serviços privilegiados.

Teste: `bash tests/test-project-packages.sh`. Referências: https://www.gnu.org/software/bash/manual/bash.html e https://manpages.ubuntu.com/manpages/resolute/pt/man8/apt-get.8.html.
