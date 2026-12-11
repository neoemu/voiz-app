# syntax=docker/dockerfile:1
#
# Imagem do servidor MCP de backup do Voiz. O contexto é a raiz do repositório, porque o pacote
# compila os arquivos de voiz/Services/MCP/Core por um link simbólico:
#
#   docker build -f mcp-server/Dockerfile -t voiz-mcp-server .
#
# O Dockerfile.dockerignore ao lado limita o contexto a esses arquivos e ao pacote.

FROM swift:6.2-noble AS build
WORKDIR /src
COPY voiz/Services/MCP/Core voiz/Services/MCP/Core
COPY mcp-server mcp-server
WORKDIR /src/mcp-server
RUN swift build -c release --static-swift-stdlib --product voiz-mcp-server \
    && install -m 0755 "$(swift build -c release --show-bin-path)/voiz-mcp-server" /usr/local/bin/voiz-mcp-server

FROM ubuntu:24.04
# FoundationNetworking usa a libcurl do sistema para falar com o S3/R2.
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates libcurl4t64 tzdata \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --system --no-create-home --uid 10001 voiz
COPY --from=build /usr/local/bin/voiz-mcp-server /usr/local/bin/voiz-mcp-server
USER voiz
EXPOSE 39771
ENTRYPOINT ["/usr/local/bin/voiz-mcp-server"]
