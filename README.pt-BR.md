# mac-use (Português do Brasil)

Read this in: [English](README.md)

### Por que usar o mac-use?

O mac-use foi feito para conviver com o uso normal do Mac e com outras ferramentas de controle do computador que sejam compatíveis. Em janelas nativas, ele usa por padrão Acessibilidade em segundo plano na janela exata que você escolheu, sem ativá-la nem mover o cursor físico; o envio em primeiro plano e o movimento do ponteiro do desktop exigem pedido explícito. Ele cede a vez enquanto você digita no alvo ou passa o cursor sobre ele; quando nenhum caminho discreto resolve, o agente pode seguir em frente mesmo assim, a menos que você tenha dito que não quer ser interrompido. O bloqueio compartilhado coordena as ações com outras ferramentas que respeitam o mesmo bloqueio, incluindo o RemoteCode. Não é possível garantir que ferramentas que ignoram esse bloqueio não entrem em conflito. No Chrome, o mac-use abre abas em segundo plano, mantém essas abas renderizando ali e cede a aba assim que você a seleciona.

### O que você precisa

- macOS 14 ou mais recente
- Xcode Command Line Tools (`xcode-select --install`)
- Um cliente MCP: Distill, Codex, Claude Code ou Grok Build
- Google Chrome somente se você quiser usar as ferramentas do navegador

### 1. Compile o servidor MCP

Abra o Terminal e execute:

```sh
git clone git@github.com:samuelfaj/mac-use.git
cd mac-use
swift build -c release
```

Se você não usa SSH do GitHub, substitua o primeiro comando pela URL que costuma usar. Mantenha essa pasta no mesmo lugar depois da instalação. Os clientes MCP abaixo iniciam o mesmo executável dentro dessa pasta.

### 2. Conecte ao seu cliente MCP

Execute **apenas um** comando, de acordo com o cliente que você usa, dentro da pasta `mac-use`:

- **Distill:**

  ```sh
  distill mcp add mac-use -- "$(pwd)/.build/release/mac-use-mcp"
  distill mcp doctor mac-use
  ```

- **Codex:**

  ```sh
  codex mcp add mac-use -- "$(pwd)/.build/release/mac-use-mcp"
  ```

- **Claude Code:**

  ```sh
  claude mcp add --scope user mac-use -- "$(pwd)/.build/release/mac-use-mcp"
  ```

- **Grok Build:**

  ```sh
  grok mcp add --scope user mac-use -- "$(pwd)/.build/release/mac-use-mcp"
  ```

Se o cliente já estiver aberto, reinicie-o depois de adicionar o servidor. No Claude Code, aprove o servidor se aparecer uma solicitação. Mantenha o repositório no mesmo caminho; cada cliente inicia o executável a partir dele.

### Instale a skill do agente globalmente

Instale a [skill mac-use](skills/mac-use/SKILL.md) incluída neste repositório para Codex, Claude Code e Distill/Grok Build (que compartilham `~/.grok/skills`):

```sh
for root in "$HOME/.codex/skills" "$HOME/.claude/skills" "$HOME/.grok/skills"; do
  mkdir -p "$root/mac-use"
  cp "skills/mac-use/SKILL.md" "$root/mac-use/SKILL.md"
done
```

Inicie uma nova sessão do cliente após instalar. A skill exige fechar os recursos criados pelo agente inclusive em caso de erro, preservar os recursos do usuário e verificar a limpeza. O MCP também fornece um lembrete. São instruções para o agente, não um isolamento automático; o perfil compartilhado do Chrome mantém histórico e dados dos sites.

### 3. Permita o acesso do macOS às janelas nativas

Quando o macOS solicitar, permita **Acessibilidade** e **Gravação de Tela** para o aplicativo que inicia seu cliente MCP. Essas permissões são necessárias apenas para controlar janelas nativas do macOS. Você pode usar a ferramenta MCP `doctor` em uma janela para verificar as permissões.

### 4. Opcional: configure o Chrome

A extensão do Chrome está incluída neste repositório. Carregue-a no mesmo perfil do Chrome que pretende usar com o mac-use:

1. Abra `chrome://extensions`.
2. Ative o **Modo do desenvolvedor**.
3. Clique em **Carregar sem compactação** e selecione a pasta `chrome-extension` dentro da pasta clonada `mac-use`.
4. Abra os detalhes da extensão e copie o **ID** de 32 letras. A imagem mostra onde encontrá-lo.

   ![Página de detalhes da extensão do Chrome com o ID destacado](docs/images/chrome-extension-id.jpg)

5. No Terminal, dentro da pasta `mac-use`, registre a extensão com o host nativo. Troque o ID de exemplo pelo ID exibido no Chrome:

   ```sh
   .build/release/mac-use-mcp install-chrome-host SEU_ID_DE_32_LETRAS
   ```

6. Clique no ícone da extensão mac-use no Chrome. O indicador deve mostrar **ON**. A extensão se conecta sozinha e reconecta automaticamente a cada 30 segundos se cair; o clique só força uma nova tentativa imediata. No seu cliente MCP, chame `browser_status`; a resposta deve trazer `state: "connected"`. Qualquer outro estado (`busy`, `outdated`, `not_connected`, `not_installed`) vem com uma dica dizendo o que fazer, e o `health_report` inclui a mesma verificação.

A extensão usa o sistema de mensagens nativas do Chrome para se conectar ao servidor MCP. Se você mover o repositório ou recarregar a extensão e o ID mudar, execute novamente o comando de registro com o caminho ou ID atualizado. Use uma janela normal do Chrome, não o modo anônimo.

### Teste

- Para uma janela nativa, chame `list_windows` e use os dados exatos da janela com as ferramentas correspondentes do mac-use.
- Para o Chrome, chame `browser_status` e depois `browser_open` com um endereço `http://` ou `https://`. Uma nova aba será aberta em segundo plano. As abas abertas pelo mac-use são colocadas em um grupo de abas recolhido chamado "mac-use"; mover uma aba para fora do grupo ou selecioná-la devolve o controle a você. Use `browser_snapshot` para conferir a página e `browser_act` para executar as ações disponíveis.

`distill mcp doctor` verifica se o servidor MCP inicia e disponibiliza as ferramentas. Ele não verifica as permissões do macOS nem a conexão com o Chrome.

### Opcional: use cua Spaces quando disponível

Se a CLI do [cua](https://github.com/trycua/cua) estiver instalada (`curl -fsSL https://cua.ai/install.sh | sh` e depois `cua auth login`), a ferramenta somente leitura `cua_status` lista seus [cua Spaces](https://spaces.cua.ai/). Os agentes devem preferir um Space, pelo servidor MCP `cua`, para tarefas que não precisam dos seus próprios apps, arquivos ou sessões logadas, assim seu Mac não é mexido. O mac-use apenas detecta os Spaces; ele não os controla. Se o `cua` estiver fora do `PATH` do cliente MCP, defina `CUA_BIN` com o caminho completo.

### Ferramentas de paridade com cua-driver

Inspirados no [cua-driver do trycua/cua](https://github.com/trycua/cua/tree/main/libs/cua-driver), estes grupos ampliam as ferramentas existentes:

- **Aplicativos:** `list_apps`, `launch_app`, `kill_app`, `bring_to_front`. Inicie em segundo plano; force o encerramento somente de aplicativos que você iniciou. `bring_to_front` ativa de forma explícita e persistente; não é uma alternativa automática para enviar entrada.
- **Desktop:** `list_windows`, `get_accessibility_tree` (resumo de aplicativos e janelas), `get_desktop_state` (captura da tela inteira), `get_screen_size`, `get_cursor_position`, `move_cursor`. O movimento com escopo de janela só atualiza a sobreposição do agente; `scope: "desktop"` move o ponteiro real.
- **Entrada:** `click`, `double_click`, `right_click`, `drag`, `scroll`, `type_text`, `press_key`, `hotkey` e as ferramentas de entrada existentes. Segundo plano é o padrão. As ferramentas que expõem `delivery_mode` aceitam `"background"` ou `"foreground"`; somente um `delivery_mode: "foreground"` explícito ativa temporariamente o alvo e restaura o aplicativo anterior depois. As mutações são recusadas com `human_activity` quando a proteção detecta o usuário no alvo. O agente primeiro procura um caminho que não atrapalhe você; se não houver, ele repete a chamada com `allow_while_user_active: true`, a menos que você tenha dito que não quer ser interrompido.
- **Menus e geometria da janela:** `invoke_menu` percorre um caminho exato de menu e recusa itens ausentes, ambíguos ou desabilitados; `set_value` altera um controle compatível; `set_window_frame` muda posição e tamanho e verifica por leitura posterior.
- **Verificação:** `verify_state` retorna `pass`, `fail` ou `unknown` para expectativas estruturadas e verificações em linguagem natural com `expect.criteria`, avaliadas pelo modelo de decisão (de 1 a 8 strings não vazias, com até 200 caracteres cada; por exemplo, `expect: {"criteria": ["O botão Salvar está visível"]}`). Um resultado desconhecido não comprova sucesso.
- **Área de transferência:** `clipboard_read` (texto somente com `include_text: true`) e `clipboard_write` (texto, imagem ou arquivo). Registre o conteúdo anterior antes de sobrescrever e restaure somente se o usuário não tiver alterado o conteúdo desde então.
- **Configuração, permissões e diagnóstico:** `get_config`, `set_config`, `check_permissions`, `health_report` e `doctor`. A configuração fica em `~/.mac-use/config.json`; use o diagnóstico para verificar os requisitos da plataforma em vez de presumir que permissões ou utilitários estão disponíveis.
- **Sessões e cursor do agente:** `start_session`, `end_session`, `get_session_state`; `set_agent_cursor_enabled`, `set_agent_cursor_theme`, `set_agent_cursor_motion`, `get_agent_cursor_state`. A sobreposição visual deixa os cliques passarem, não toma o foco e nunca move o ponteiro real. Registre a identidade da sessão e encerre as sessões que iniciar.
- **Gravação e reprodução de trajetórias:** `start_recording`, `stop_recording`, `get_recording_state`, `replay_trajectory`. Cada `turn-0000N/` guarda `action.json`, `before.png` e `after.png`. O vídeo opcional usa ScreenCaptureKit no macOS 15+; em outras versões, ele é omitido. Pare as gravações que iniciar. Elas podem conter argumentos de ações e imagens sensíveis; proteja os arquivos. A reprodução repete ações reais e exige a mesma autorização e as mesmas verificações da execução ao vivo.
- **Aba própria do Chrome:** as ferramentas existentes `browser_open`, `browser_snapshot`, `browser_act`, `browser_close`, `browser_status`, mais `browser_navigate`, `browser_click`, `browser_type` (`insert_text` ou `keystrokes`), `browser_pointer` (passar o ponteiro, clique direito, clique duplo, rolagem, arraste), `browser_dialog` (inspecionar, aceitar, dispensar, texto de um diálogo de entrada), `browser_set_input_files`, `browser_download` e `page` (`execute_javascript`, `get_text`, `query_dom`, `click_element`, `insert_text`, `type_keystrokes`). Atuam somente na aba da sessão, nunca em abas arbitrárias do usuário. Use referências novas após mutações e ceda o controle quando o usuário assumir.

A extensão do Chrome adiciona as permissões `"debugger"` e `"downloads"` para entrada confiável, diálogos, seleção de arquivos e downloads. Recarregue a extensão atualizada e aprove os novos pedidos de permissão. O Chrome mostra sua barra amarela de **depuração** do `browser_open` até o `browser_close`: o depurador fica conectado para que a aba em segundo plano continue renderizando e o Chrome não a congele. Isso não concede controle sobre outras abas.

As ferramentas nativas exigem Acessibilidade e, para capturas, Gravação de Tela. As ferramentas AX e as proteções de foco anteriores continuam disponíveis; as novas ferramentas de entrada expõem modos de envio explícitos.

### Modelo de decisão primeiro

Um modelo de decisão é a principal vantagem: prefira decisões tipadas e baratas em vez de pedir ao LLM da sessão que leia capturas. Use `jev_decide` para um passo, `run_subtask` para uma tarefa nativa de vários passos limitada, e `verify_state` com `expect.criteria` em linguagem natural para verificar o resultado. Para o Chrome, use `jev_decide` com `browser: true` na aba própria. Os nomes das ferramentas mantêm o prefixo `jev` por compatibilidade.

Com `OPENROUTER_API_KEY`, toda decisão vai para o `nace-ai/drex-max-v2` da Nace.AI no OpenRouter. O `liquid/d1.3-ultra` da Liquid (mesmo endpoint e mesma chave) só responde quando o drex-max-v2 está inacessível: erro de rede, timeout (5 s para texto, 10 s com imagem) ou HTTP 404, 408, 429 ou 5xx. Uma requisição rejeitada (HTTP 400, 401, 402 ou 422) é erro e nunca é repetida no fallback. Sem `OPENROUTER_API_KEY`, `JEV_API_KEY` ou `TYPESAFE_API_KEY` chamam o Jev da TypeSafe diretamente, sem fallback. Toda resposta informa em `engine` o modelo que decidiu; uma resposta de fallback traz também `fallback_reason` e é menos calibrada que o drex-max-v2.

O `jev_decide` e o `verify_state` nativos enviam ao modelo rótulos, papéis, título da janela e texto de objetivo ou critérios filtrados, nunca valores de campos ou segredos como texto, junto com uma captura da janela exata com no máximo 1024 px no lado maior. A captura mostra tudo o que a janela mostra, inclusive o conteúdo dos campos. A captura existe porque uma exportação concluída, uma chave que já está ligada ou um upload em andamento muitas vezes só aparecem nos pixels; só com rótulos o modelo pode escolher o controle errado com alta confiança. Uma janela com campo de texto seguro nunca é capturada; nesse caso, ou quando a captura falha, a decisão usa só os rótulos. Os resultados trazem `image_attached`, e `image_skip_reason` quando nenhuma captura foi enviada. Capturas e rótulos vão para o OpenRouter e para o provedor do modelo e podem conter informações privadas. O `run_subtask` envia rótulos, valores dos elementos e linhas de OCR, com as entradas secretas ocultadas, e nenhuma captura; `browser: true` envia só os rótulos da aba.

Sem chave, use os candidatos ou as evidências locais retornados com o LLM da sessão; não afirme que uma verificação do modelo passou. Um erro do modelo configurado não significa sucesso nem permissão para agir. O modelo aconselha; nunca autoriza ações com consequências.

`jev_decide` sugere um passo. Com chave, a resposta também traz até três `alternatives`, seus `signals` (`complete`, `consequential`, `authorized`) e um `reason` quando retorna `BLOCKED`, para o LLM da sessão conferir a sugestão ou perguntar a você. Sem chave, retorna candidatos seguros para o LLM da sessão escolher. Se os modelos configurados falharem, a ferramenta retorna erro em vez de trocar em silêncio. Nenhum dos dois caminhos clica em nada.

### Ferramentas de janelas nativas

- `get_ui_tree` devolve uma linha por elemento (`- [ax_12] AXButton "Save"`), 250 por padrão. `query` traz só as linhas que combinam, com seus ancestrais, `max_elements` muda o limite e `format: "json"` devolve a árvore aninhada.
- Um id `ax_<n>` continua apontando para o elemento que foi lido enquanto o resto da janela muda, desde que você passe o `state_token` daquela leitura como `expected_state_token`. `stale_state_token` significa que aquele elemento mudou ou que a leitura já tem mais de oito leituras.
- `screenshot` é reduzido para `max_image_dimension` no lado maior (1366 por padrão, `0` para o quadro nativo) e informa `image_size`. As coordenadas de clique são pixels dessa imagem.
- Os resultados das ações trazem `effect`: `ui_changed` quando o app reagiu, senão `unverified`. Uma janela do Chromium totalmente coberta por outras não recebe entrada, e o resultado avisa.
- `press_key` e `hotkey` aceitam `element_id` para dar foco a um elemento antes. Em `type_text`, uma quebra de linha ou tabulação vira a tecla Return ou Tab de verdade.
- `run_steps` executa várias chamadas de uma vez, para na primeira falha e pode ler a janela uma vez no fim. Argumentos desconhecidos são recusados com a lista dos aceitos. Os antigos `left_click`, `right_click`, `type`, `key`, `mouse_move` e `cursor_position` continuam funcionando, mas não aparecem mais na lista.
- Aperte Esc duas vezes em até um segundo para parar `run_steps` ou `run_subtask` antes do próximo passo.
- `click_element` e `set_value` aceitam `element_id` (o id `ax_<n>` do `get_ui_tree` cujo token você passa) ou `role` mais `label`, nunca os dois. `set_value` preenche campos e combos, ajusta sliders e caixas de seleção e escolhe itens de menus pop-up. `menu_shortcut` aciona o item de menu habilitado associado a um atalho como `MOD+S`.
- `get_ui_tree` aceita `ocr: auto|always|never`. O texto OCR é anexado após a árvore em uma linha `ocr:` e exige permissão de Gravação de Tela; sem ela, a árvore volta com um `ocr_error`.
- Janelas minimizadas e apps ocultos funcionam com as ferramentas somente AX (`get_ui_tree`, `click_element`, `set_value`, `menu_shortcut`). As ferramentas anteriores de ponteiro e teclado precisam antes de um pedido explícito de `restore_window`; as novas seguem as regras de envio acima.
- As mutações esperam a interface estabilizar e retornam uma observação nova com `settle_ms` e `settled`.
- `jev_decide` também aceita `allowed_risks` (`delete`, `send`, `purchase`, `close`: controles dessas categorias ficam ocultos, a menos que listados), `min_confidence` e `min_margin` (0 a 1).
- `run_subtask` exige `OPENROUTER_API_KEY` ou uma chave do Jev. Passe `goal`, `verification` (lista não vazia) e, opcionalmente, `constraints`, `inputs`, `max_actions` (padrão 30), `shortcuts`, `allowed_risks`, `secret_inputs` (chaves de `inputs` digitadas mas nunca mostradas ao modelo nem retornadas), `dry_run`, `min_confidence`, `min_margin`. Ele observa, pede um passo ao modelo de decisão, age e repete; retorna `SUBTASK_COMPLETE`, `BLOCKED`, `NEEDS_INPUT`, `NEEDS_AGENT` ou `DRY_RUN`. O texto digitado vem somente de `inputs`.
- Extensão do Chrome: `browser_act` espera a página estabilizar e retorna um snapshot novo, então os `ref` anteriores ficam obsoletos. Também trata opções de select e preenchimento, ignora elementos cobertos e informa mudanças em regiões ao vivo.

### Se o Chrome mostrar "Specified native messaging host not found"

O registro do host nativo está ausente ou não corresponde ao ID da extensão. Na pasta `mac-use`, execute novamente o comando de registro com o ID atual de `chrome://extensions`. Depois, clique no ícone da extensão para conectar. Confira se `.build/release/mac-use-mcp` continua no mesmo caminho e se a extensão está carregada no perfil do Chrome que você está usando.

### Privacidade e controle

A extensão do Chrome pode ler o texto das páginas e os valores dos formulários, exceto senhas. Ela pode clicar, preencher campos, digitar e rolar em abas que abriu. Ela nunca age em uma aba que não abriu. Ao selecionar uma aba automatizada, você retoma o controle; o agente só continua nela quando o trabalho não pode ir para uma nova aba em segundo plano e você não pediu para não ser interrompido. Quando `browser_close` é chamado ou a extensão se desconecta, ela tenta fechar somente as abas que criou e que ainda aparentam estar inativas e não terem sido selecionadas pelo usuário. O Chrome não torna atômicas a verificação de atividade e a remoção da aba; portanto, uma seleção que coincida com a remoção ainda pode resultar no fechamento. O conteúdo e as capturas das páginas ficam visíveis para a sessão do Distill. Não use essas ferramentas em páginas com informações que você não queira compartilhar com essa sessão. A extensão solicita acesso a sites HTTP e HTTPS para poder operar nas páginas que você pedir para abrir.

### Agradecimentos

Obrigado a [shhivv](https://github.com/shhivv) e ao [arc-cua](https://github.com/shhivv/arc-cua), a inspiração para `run_subtask`, `set_value`, `menu_shortcut`, `allowed_risks`, `secret_inputs`, percepção por OCR, estabilização da interface e ids de elementos.
