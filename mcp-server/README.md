# Servidor MCP de backup do Voiz

Servidor MCP **somente leitura** que serve suas reuniões a partir do backup remoto do Voiz, sem precisar do Mac ligado. Ele roda em Linux ou macOS, por exemplo numa VPS pessoal, e lê o mesmo bucket ou pasta em que o app grava os backups.

- Tools: `search_meetings`, `get_meeting` e `get_meeting_transcript`, com as mesmas respostas do MCP local do app. Edição de participantes, ditados e áudio nunca são expostos.
- Transporte: Streamable HTTP, só `POST /mcp`, autenticação por `Authorization: Bearer <token>`.
- Fonte: Cloudflare R2, S3 ou compatível (MinIO, Garage, SeaweedFS), ou uma pasta local com o mesmo layout (por exemplo uma cópia feita com `rclone sync` de um backup no Dropbox ou Google Drive).
- O núcleo do protocolo é o mesmo código do app (`voiz/Services/MCP/Core`, ligado em `Sources/VoizMCPCore` por link simbólico).

## Como funciona

A cada intervalo (60 s por padrão) o servidor lê `snapshots/index.json`. Quando o snapshot mais recente muda, baixa o manifest e apenas os documentos de texto que o MCP usa: as reuniões (`session.json`), as pastas e o estado de visibilidade. Áudio, ditados, chats e preferências não são baixados. Cada arquivo é conferido pelo tamanho e pelo SHA-256 do manifest; se algo falhar, o snapshot anterior continua no ar. Reuniões na lixeira do app ficam de fora, como no app.

Tudo fica em memória: o servidor não grava nada em disco nem no bucket.

## Segurança

- **Não exponha a porta na internet.** O servidor foi feito para `127.0.0.1` ou para a sua tailnet (Tailscale). Não há TLS nem OAuth; para acesso público, coloque um proxy com TLS e autenticação forte na frente.
- Gere o token com `openssl rand -hex 32` (mínimo de 32 caracteres) e passe por arquivo (`VOIZ_MCP_TOKEN_FILE`) em vez de variável de ambiente quando puder.
- Use uma credencial do bucket **só de leitura** (no R2: token de API com "Object Read only" restrito ao bucket do backup). A credencial que o app usa para gravar não deve ir para o servidor.
- O cabeçalho `Host` precisa estar em `VOIZ_MCP_ALLOWED_HOSTS` e qualquer `Origin` é recusado, o que bloqueia páginas web e DNS rebinding.
- Limites: 16 conexões simultâneas, uma requisição por conexão, 256 KiB por requisição, prazos de leitura e escrita, e limite de tentativas de autenticação e de requisições (rajada de 20, depois 5 por segundo).
- Os logs têm só contagens e o ID do snapshot; nunca o token, as chaves ou o conteúdo das reuniões.
- O backup do Voiz não é criptografado: quem lê o bucket lê as reuniões. Proteja o bucket e a máquina do servidor como protegeria o Mac.

## Configuração

| Variável | Padrão | Descrição |
| --- | --- | --- |
| `VOIZ_MCP_TOKEN` ou `VOIZ_MCP_TOKEN_FILE` | obrigatório | Token Bearer dos clientes. |
| `VOIZ_MCP_HOST` | `127.0.0.1` | Endereço de escuta. Fora do loopback, exige `VOIZ_MCP_ALLOWED_HOSTS`. |
| `VOIZ_MCP_PORT` | `39771` | Porta. |
| `VOIZ_MCP_ALLOWED_HOSTS` | `127.0.0.1`, `localhost` e `[::1]`, com e sem a porta | Valores aceitos no cabeçalho `Host`, separados por vírgula, por exemplo `100.64.0.10:39771,vps.tail1234.ts.net:39771`. |
| `VOIZ_MCP_REFRESH_SECONDS` | `60` | Intervalo de checagem do backup (15 a 86400). |
| `VOIZ_BACKUP_DIR` | | Pasta com `snapshots/` e `blobs/`. Use esta **ou** as variáveis de bucket abaixo. |
| `VOIZ_BACKUP_S3_BUCKET` | | Bucket do backup. |
| `VOIZ_BACKUP_R2_ACCOUNT_ID` | | Account ID do Cloudflare; monta `https://<id>.r2.cloudflarestorage.com`. |
| `VOIZ_BACKUP_S3_ENDPOINT` | | Endpoint S3 explícito (https; http só em localhost). Para R2 com jurisdição, use o endpoint mostrado no painel. |
| `VOIZ_BACKUP_S3_PREFIX` | `voiz-backups` | O mesmo prefixo configurado no app. Definida e vazia, lê da raiz do bucket. |
| `VOIZ_BACKUP_S3_REGION` | `auto` | Região da assinatura SigV4 (`auto` no R2). |
| `VOIZ_BACKUP_S3_ACCESS_KEY_ID` e `VOIZ_BACKUP_S3_SECRET_ACCESS_KEY` (ou `_FILE`) | | Credencial só de leitura. |

## Rodar

Com Swift 6.2 ou posterior:

```sh
cd mcp-server
swift build -c release
VOIZ_MCP_TOKEN_FILE=/etc/voiz-mcp/token \
VOIZ_BACKUP_S3_BUCKET=meu-bucket \
VOIZ_BACKUP_R2_ACCOUNT_ID=SEU_ACCOUNT_ID \
VOIZ_BACKUP_S3_ACCESS_KEY_ID_FILE=/etc/voiz-mcp/r2-key-id \
VOIZ_BACKUP_S3_SECRET_ACCESS_KEY_FILE=/etc/voiz-mcp/r2-secret \
.build/release/voiz-mcp-server
```

Com Docker, a partir da raiz do repositório:

```sh
docker build -f mcp-server/Dockerfile -t voiz-mcp-server .
docker run --rm --network host \
  -v /etc/voiz-mcp:/run/voiz:ro \
  -e VOIZ_MCP_TOKEN_FILE=/run/voiz/token \
  -e VOIZ_BACKUP_S3_BUCKET=meu-bucket \
  -e VOIZ_BACKUP_R2_ACCOUNT_ID=SEU_ACCOUNT_ID \
  -e VOIZ_BACKUP_S3_ACCESS_KEY_ID_FILE=/run/voiz/r2-key-id \
  -e VOIZ_BACKUP_S3_SECRET_ACCESS_KEY_FILE=/run/voiz/r2-secret \
  voiz-mcp-server
```

Enquanto o primeiro snapshot não carrega, `initialize` e `tools/list` já respondem e as tools devolvem HTTP 503 com `Retry-After`. `SIGTERM` e `SIGINT` encerram o servidor de forma limpa.

### Cliente na mesma máquina

Aponte o cliente MCP para `http://127.0.0.1:39771/mcp` com o token como chave de API (`Authorization: Bearer`). Se o cliente roda em Docker Compose, uma opção é colocar o servidor no mesmo namespace de rede do cliente (`network_mode: "service:<cliente>"`), assim `127.0.0.1` funciona dos dois lados sem abrir porta no host.

### Cliente pela tailnet

Escute no IP da tailnet e liste os nomes pelos quais os clientes chegam:

```sh
VOIZ_MCP_HOST=100.64.0.10 \
VOIZ_MCP_ALLOWED_HOSTS=100.64.0.10:39771,vps.tail1234.ts.net:39771 \
...
```

## Testes

```sh
cd mcp-server
swift test
```

Os testes usam apenas dados sintéticos e cobrem a leitura do backup (visibilidade, resumos antigos, falantes, integridade), a assinatura SigV4 com o vetor da documentação da AWS, a política HTTP (Host, Origin, Bearer, limites) e o servidor TCP de ponta a ponta. No app, `voizTests/MCP/MCPBackupParityTests.swift` confere que o servidor responde igual ao MCP local para os mesmos dados.

## Licenças

O servidor é MIT, como o resto do repositório. Ele depende de [SwiftNIO](https://github.com/apple/swift-nio) e [swift-crypto](https://github.com/apple/swift-crypto), ambos Apache 2.0, com as versões fixadas em `Package.resolved`. Quem distribuir o binário ou a imagem deve manter os avisos de licença dessas dependências.
