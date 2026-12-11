# Segurança

Não inclua tokens, transcrições reais, gravações, arquivos de biblioteca, cookies ou credenciais em issues, logs ou exemplos. Ao relatar um problema, use a versão/build, passos com dados sintéticos e os arquivos de código relevantes.

Relate vulnerabilidades pelo **Private vulnerability reporting do GitHub**: abra [Security → Advisories → Report a vulnerability](https://github.com/neoemu/voiz-app/security/advisories/new). O relato é privado para os mantenedores. Não abra issues ou PRs públicos com detalhes de uma vulnerabilidade. Se o formulário não estiver disponível, solicite um contato privado ao mantenedor sem revelar os detalhes publicamente.

Um relato deve informar a versão/build ou commit, passos de reprodução com dados sintéticos, comportamento observado e impacto esperado. Envie somente o mínimo necessário; não inclua chaves ou dados reais de terceiros. Ainda não há prazo de resposta garantido ou programa de recompensas anunciado.

O app guarda dados localmente. Os provedores de IA escolhidos pelo usuário podem receber conteúdo enviado para processamento. Downloads de modelos e integrações externas usam rede. O servidor MCP do app deve continuar restrito ao loopback com as proteções de acesso configuradas. O servidor MCP de backup (`mcp-server/`) é somente leitura e deve escutar apenas no loopback ou numa rede privada, com token Bearer, allowlist de `Host` e credencial de bucket só de leitura; não o exponha publicamente sem TLS e autenticação forte na frente.

Builds de contribuidores usam seu próprio certificado de desenvolvimento e não recebem automaticamente o canal oficial. Atualizações oficiais exigem assinatura, notarização e validação Sparkle; desabilitar essas verificações não é um procedimento de recuperação.
